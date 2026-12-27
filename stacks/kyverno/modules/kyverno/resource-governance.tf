
# =============================================================================
# Tier-Based Resource Governance
# =============================================================================
# default (limit) = defaultRequest (request) to give Guaranteed QoS and prevent
# memory overcommit. Changed 2026-03-14 after node2 OOM crash caused by 250%
# memory overcommit (61GB limits on 24GB node).
#
# Four layers of protection against noisy neighbor issues:
# 1. PriorityClasses - critical services survive resource pressure
# 2. LimitRange defaults (Kyverno generate) - auto-inject defaults for containers without resources
# 3. ResourceQuotas (Kyverno generate) - hard ceiling on namespace resource consumption
# 4. Priority injection (Kyverno mutate) - set priorityClassName based on namespace tier label

locals {
  governance_tiers    = ["0-core", "1-cluster", "2-gpu", "3-edge", "4-aux"]
  excluded_namespaces = ["kube-system", "metallb-system", "kyverno", "calico-system", "calico-apiserver"]

  # gpumem-declaration exclude list (Layer 6, below). Four namespaces on top of
  # the base set, each holding a GPU tenant that is seatless ON PURPOSE, so
  # Enforce must not reject its pods:
  #
  #   nvidia    — the GPU operator's own namespace. gpu-pod-exporter is a
  #               DaemonSet that requests a time-slice to read NVML and holds no
  #               VRAM (26 weeks of gpu_pod_memory_used_bytes carry no series for
  #               this namespace). A DaemonSet pod rejected at admission is the
  #               worst failure mode this policy has, and the operator owns and
  #               recreates 11 other DaemonSets here, so the whole namespace is
  #               out.
  #   llama-cpp — llama-swap is the opportunistic tenant by design (ADR-0016):
  #               it fills whatever slack the seated tenants leave, ~7 GiB when
  #               qwen3-8b is loaded, idle almost always. A seat would either
  #               strand that memory or make it Pending.
  #   stremio   — NVENC transcode server, measured zero VRAM.
  #   ytdlp     — yt-highlights, Sablier-parked at 0 replicas, measured zero VRAM.
  #   verify    — the GPU verify probe (stacks/nvidia/verify.sh): one pod runs
  #               nvidia-smi and the CUDA vectorAdd sample for a few seconds,
  #               then exits. A seat would make it Pending whenever the card is
  #               fully seated (52 MiB of 14200 unallocated on 2026-10-10), and
  #               the check exists to prove a slot still works after an
  #               upgrade. Added 2026-10-10 (software-currency verify Jobs).
  #
  # These are the three the bead names as deliberate, plus the exporter and the
  # verify probe. Adding a GPU workload to one of these namespaces escapes the
  # check, same caveat as the base excluded set.
  gpumem_excluded_namespaces = concat(local.excluded_namespaces, ["nvidia", "llama-cpp", "stremio", "ytdlp", "verify"])

  # restart-group label values per priority group. The old values
  # (2-must-have, 3-user-facing, 4-nice-to-have) stay listed until every
  # namespace carries a new one (docs/plans/2026-12-27-priority-follows-restart-group.md).
  user_facing_groups  = ["2-user-facing", "2-must-have", "3-user-facing"]
  nice_to_have_groups = ["3-nice-to-have", "4-nice-to-have"]

  # One PriorityClass per restart group, a -gpu twin that wins only inside
  # its group, ci for the woodpecker namespace and guest for Cloud's p-*
  # namespaces. A GPU twin sits below the next group up, so a GPU pod never
  # evicts a running pod of a higher group (Viktor, 2026-12-27).
  priority_classes = {
    "critical-gpu"     = { value = 1050000, preempt = true, description = "GPU pods in restart group 1-critical." }
    "critical"         = { value = 1000000, preempt = true, description = "Restart group 1-critical: networking, DNS, ingress, sign-in, secrets, databases, storage. Namespaces with no restart-group label." }
    "user-facing-gpu"  = { value = 650000, preempt = true, description = "GPU pods in restart group 2-user-facing." }
    "user-facing"      = { value = 600000, preempt = true, description = "Restart group 2-user-facing: apps people use every day." }
    "ci"               = { value = 300000, preempt = true, description = "Every pod in the woodpecker namespace. Preempts only nice-to-have and guest pods." }
    "nice-to-have-gpu" = { value = 150000, preempt = true, description = "GPU pods in restart group 3-nice-to-have. Preempts only non-GPU nice-to-have and guest pods." }
    "nice-to-have"     = { value = 100000, preempt = false, description = "Restart group 3-nice-to-have. Never preempts." }
    "guest"            = { value = 50000, preempt = false, description = "Cloud Project namespaces (p-*): invited users' apps. Never preempts." }
  }
}

# -----------------------------------------------------------------------------
# Layer 1: PriorityClasses
# -----------------------------------------------------------------------------
# Values stay well below system-cluster-critical (2,000,000,000)

resource "kubernetes_priority_class_v1" "group" {
  for_each = local.priority_classes
  metadata {
    name = each.key
  }
  value             = each.value.value
  global_default    = false
  preemption_policy = each.value.preempt ? "PreemptLowerPriority" : "Never"
  description       = each.value.description
}

# The classes below are the old tier set. Pods still name them until every
# stack drops its hand-set class; they are deleted in step 7 of the plan.

resource "kubernetes_priority_class" "tier_0_core" {
  metadata {
    name = "tier-0-core"
  }
  value             = 1000000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "Critical infrastructure: ingress, DNS, VPN, auth, monitoring"
}

resource "kubernetes_priority_class" "tier_1_cluster" {
  metadata {
    name = "tier-1-cluster"
  }
  value             = 800000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "Cluster services: Redis, metrics, security"
}

resource "kubernetes_priority_class" "tier_2_gpu" {
  metadata {
    name = "tier-2-gpu"
  }
  value             = 600000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "GPU workloads: Immich, Ollama, Frigate"
}

resource "kubernetes_priority_class" "gpu_workload" {
  metadata {
    name = "gpu-workload"
  }
  value             = 1200000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "GPU-pinned workloads. Higher than all user tiers. Auto-injected by Kyverno on pods requesting nvidia.com/gpu."
}

# One class above gpu-workload, for GPU pods that win the card over the other
# GPU tenants. Viktor, 2026-11-30: "TV is high priority on the GPU". Only the
# tv Transcoder sets it. A pod that sets this class keeps it, because
# inject-gpu-workload-priority skips it. When the gpumem budget on k8s-node1
# is short, the scheduler evicts lower-priority pods to seat it. Normal tv
# deploys fit without that, because the emulator sleeps first.
resource "kubernetes_priority_class" "gpu_workload_first" {
  metadata {
    name = "gpu-workload-first"
  }
  value             = 1300000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "GPU pods that win the card over other GPU tenants (the tv Transcoder). Set explicitly; inject-gpu-workload-priority leaves it alone."
}

resource "kubernetes_priority_class" "tier_3_edge" {
  metadata {
    name = "tier-3-edge"
  }
  value             = 400000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "User-facing services: mail, file sync, dashboards"
}

resource "kubernetes_priority_class" "tier_4_aux" {
  metadata {
    name = "tier-4-aux"
  }
  value             = 200000
  global_default    = false
  preemption_policy = "Never"
  description       = "Optional services: blogs, tools, experiments. Will not preempt other aux services."
}

# -----------------------------------------------------------------------------
# Layer 2: LimitRange Defaults (Kyverno Generate)
# -----------------------------------------------------------------------------
# Creates a LimitRange in each namespace based on its tier label.
# Only affects containers WITHOUT explicit resource requests/limits.
# Tiered namespaces with label resource-governance/custom-limitrange=true are
# excluded by a match condition, not the object selector, for the reason given
# under Layer 3 (bead wm-v62l): the update that adds the label then makes
# Kyverno delete the generated tier-defaults at once.

locals {
  # One GeneratingPolicy per entry. The fallback covers namespaces without a
  # tier label, except the governance-excluded set; as with the ClusterPolicy
  # rule, it does not look at resource-governance/custom-limitrange.
  # 3-edge and 4-aux are Burstable (request < limit) to reduce scheduler
  # pressure; the rest keep request = limit (2026-03-14 node2 OOM incident).
  limitrange_policies = {
    "0-core"    = { default_memory = "256Mi", request_cpu = "100m", request_memory = "256Mi", max_memory = "8Gi" }
    "1-cluster" = { default_memory = "256Mi", request_cpu = "100m", request_memory = "256Mi", max_memory = "8Gi" }
    "2-gpu"     = { default_memory = "1Gi", request_cpu = "200m", request_memory = "1Gi", max_memory = "16Gi" }
    "3-edge"    = { default_memory = "256Mi", request_cpu = "50m", request_memory = "128Mi", max_memory = "8Gi" }
    "4-aux"     = { default_memory = "256Mi", request_cpu = "50m", request_memory = "64Mi", max_memory = "4Gi" }
    "no-tier"   = { default_memory = "192Mi", request_cpu = "50m", request_memory = "128Mi", max_memory = "4Gi" }
  }
}

# Replaces the generate-limitrange-by-tier ClusterPolicy (one rule per tier).
resource "kubectl_manifest" "generate_limitrange" {
  for_each = local.limitrange_policies
  yaml_body = templatefile("${path.module}/policies/generate-from-data.yaml", {
    name        = "generate-limitrange-${each.key}"
    title       = "Generate LimitRange for ${each.key == "no-tier" ? "namespaces without a tier" : "tier ${each.key}"}"
    kind        = "LimitRange"
    object_name = "tier-defaults"
    selector = each.key == "no-tier" ? jsonencode([
      { key = "tier", operator = "DoesNotExist" },
      ]) : jsonencode([
      { key = "tier", operator = "In", values = [each.key] },
    ])
    # Double quotes only: the template puts the condition in a single-quoted YAML string.
    condition = each.key == "no-tier" ? "!(object.metadata.name in ${jsonencode(local.excluded_namespaces)})" : "!(has(object.metadata.labels) && \"resource-governance/custom-limitrange\" in object.metadata.labels && object.metadata.labels[\"resource-governance/custom-limitrange\"] == \"true\")"
    spec = jsonencode({
      limits = [{
        type           = "Container"
        default        = { memory = each.value.default_memory }
        defaultRequest = { cpu = each.value.request_cpu, memory = each.value.request_memory }
        max            = { memory = each.value.max_memory }
      }]
    })
  })
  depends_on = [helm_release.kyverno]
}

# The kyverno.io ClusterPolicy is deleted by this removal. Its rules carry
# orphanDownstreamOnPolicyDelete, so the LimitRanges stay and the
# GeneratingPolicies above adopt them.
removed {
  from = kubectl_manifest.generate_limitrange_by_tier
  lifecycle {
    destroy = true
  }
}

# -----------------------------------------------------------------------------
# Layer 3: ResourceQuotas (Kyverno Generate)
# -----------------------------------------------------------------------------
# Creates a ResourceQuota in each namespace based on its tier label.
# Sets hard ceiling on total namespace resource consumption.
# Namespaces with label resource-governance/custom-quota=true are excluded.
#
# That exclusion is a match condition, not part of the object selector. A
# webhook's object selector passes an UPDATE when the old OR the new namespace
# matches, so the update that adds the label still matched through the old
# namespace: Kyverno kept tier-quota until its hourly resync deleted it, and
# both quotas applied meanwhile (wrongmove, 2026-12-07, bead wm-epyw). A match
# condition reads only the new namespace, so the labelling update itself makes
# Kyverno delete the generated tier-quota.
#
# IMPORTANT: LimitRange (Layer 2) must exist before ResourceQuota takes effect,
# because ResourceQuota requires all pods to have resource requests set.

locals {
  resourcequota_policies = {
    "0-core"    = { limits_memory = "64Gi", pods = "100", requests_cpu = "8", requests_memory = "8Gi" }
    "1-cluster" = { limits_memory = "32Gi", pods = "30", requests_cpu = "4", requests_memory = "4Gi" }
    "2-gpu"     = { limits_memory = "32Gi", pods = "40", requests_cpu = "8", requests_memory = "12Gi" }
    "3-edge"    = { limits_memory = "32Gi", pods = "30", requests_cpu = "4", requests_memory = "4Gi" }
    "4-aux"     = { limits_memory = "16Gi", pods = "20", requests_cpu = "2", requests_memory = "3Gi" }
  }
}

# Replaces the generate-resourcequota-by-tier ClusterPolicy.
resource "kubectl_manifest" "generate_resourcequota" {
  for_each = local.resourcequota_policies
  yaml_body = templatefile("${path.module}/policies/generate-from-data.yaml", {
    name        = "generate-resourcequota-${each.key}"
    title       = "Generate ResourceQuota for tier ${each.key}"
    kind        = "ResourceQuota"
    object_name = "tier-quota"
    selector = jsonencode([
      { key = "tier", operator = "In", values = [each.key] },
    ])
    # Double quotes only: the template puts the condition in a single-quoted YAML string.
    condition = "!(has(object.metadata.labels) && \"resource-governance/custom-quota\" in object.metadata.labels && object.metadata.labels[\"resource-governance/custom-quota\"] == \"true\")"
    spec = jsonencode({
      hard = {
        "limits.memory"   = each.value.limits_memory
        pods              = each.value.pods
        "requests.cpu"    = each.value.requests_cpu
        "requests.memory" = each.value.requests_memory
      }
    })
  })
  depends_on = [kubectl_manifest.generate_limitrange]
}

removed {
  from = kubectl_manifest.generate_resourcequota_by_tier
  lifecycle {
    destroy = true
  }
}

# -----------------------------------------------------------------------------
# Layer 4: PriorityClassName Injection (Kyverno Mutate)
# -----------------------------------------------------------------------------
# Sets priorityClassName on pods from their namespace's restart-group label,
# with the -gpu twin for a pod that requests a GPU. Skips pods that already
# set a class. Replaced inject-priority-class-from-tier and
# inject-gpu-workload-priority on 2026-12-27: the namespace tier no longer
# sets priority.

resource "kubectl_manifest" "mutate_priority_from_restart_group" {
  yaml_body = templatefile("${path.module}/policies/inject-priority-class-from-restart-group.yaml", {
    exclude             = jsonencode(local.excluded_namespaces)
    user_facing_groups  = jsonencode(local.user_facing_groups)
    nice_to_have_groups = jsonencode(local.nice_to_have_groups)
  })
  depends_on = [kubernetes_priority_class_v1.group]
}

# Step 6 of docs/plans/2026-12-27-priority-follows-restart-group.md: refuse a
# pod or template that names another class than its restart group's. Added
# after a sweep found no live pod or template that differs (2026-12-27).
resource "kubectl_manifest" "validate_priority_of_restart_group" {
  yaml_body = templatefile("${path.module}/policies/require-priority-class-of-restart-group.yaml", {
    exclude             = jsonencode(local.excluded_namespaces)
    user_facing_groups  = jsonencode(local.user_facing_groups)
    nice_to_have_groups = jsonencode(local.nice_to_have_groups)
  })
  depends_on = [kubectl_manifest.mutate_priority_from_restart_group]
}


# --- ndots:2 injection ---
# Kubernetes defaults to ndots:5, which causes 4 wasted NxDomain queries per
# external DNS lookup (search domain expansion). This policy injects ndots:2
# on all pods to reduce NxDomain flood while still allowing short-name service
# resolution (e.g. "redis.redis" has 1 dot, so it still expands).
resource "kubectl_manifest" "mutate_ndots" {
  yaml_body = templatefile("${path.module}/policies/inject-ndots.yaml", { exclude = jsonencode(local.excluded_namespaces) })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }
}

# -----------------------------------------------------------------------------
# Layer 5: Automatic Cleanup of Failed/Evicted Pods
# -----------------------------------------------------------------------------
# Deletes pods in Failed phase every hour, cluster-wide.
# Prevents stale evicted pods and failed CronJob pods from accumulating.

# Grant Kyverno cleanup controller permission to delete Pods
resource "kubernetes_cluster_role_v1" "kyverno_cleanup_pods" {
  metadata {
    name = "kyverno:cleanup-controller:pods"
    labels = {
      "app.kubernetes.io/part-of"  = "kyverno"
      "app.kubernetes.io/instance" = "kyverno"
    }
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list", "watch", "delete"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "kyverno_cleanup_pods" {
  metadata {
    name = "kyverno:cleanup-controller:pods"
    labels = {
      "app.kubernetes.io/part-of"  = "kyverno"
      "app.kubernetes.io/instance" = "kyverno"
    }
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.kyverno_cleanup_pods.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "kyverno-cleanup-controller"
    namespace = "kyverno"
  }
}

resource "kubectl_manifest" "cleanup_failed_pods" {
  yaml_body = file("${path.module}/policies/cleanup-failed-pods.yaml")

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }
}

# -----------------------------------------------------------------------------
# Strip CPU Limits (Kyverno Mutate)
# -----------------------------------------------------------------------------
# Removes resources.limits.cpu from every container and initContainer at pod
# admission. Memory limits are preserved. Cluster policy: CFS throttling causes
# more harm than good for bursty single-threaded workloads (Node.js, Python
# apps). Upstream Helm charts (CrowdSec, descheduler, kubernetes-dashboard,
# nvidia gpu-operator) still ship CPU limits — this strips them declaratively
# so we don't have to fork values.yaml per chart.
#
# Cloud's Project namespaces (label cloud.viktorbarzin.me/managed=true) are
# skipped: Cloud's own ResourceQuota there counts limits.cpu, so a pod whose CPU
# limit was stripped would be refused by quota admission, which runs after this
# mutation. Projects keep the CPU limit of their Size.
#
# Scope: admission-time only. Existing pods keep their limits until restarted
# naturally (Helm upgrade, node drain, rollout). No mutateExistingOnPolicyUpdate.
#
# JSON6902 remove op fails on missing paths — per-element precondition gates
# the mutation so pods without CPU limits pass through untouched.

resource "kubectl_manifest" "mutate_strip_cpu_limits" {
  yaml_body = file("${path.module}/policies/strip-cpu-limits.yaml")

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }
}

# Apply re-trigger 2026-06-11: 87702bdc landed with [ci skip], so this stack was
# never CI-applied; tripit#26 (tour-guide redo) needs the tts GPU-priority
# exclusion live before the tts stack applies. No functional change in this commit.

# (See stacks/tts/main.tf — same apply-trigger note, tripit#26.)

# -----------------------------------------------------------------------------
# Layer 6: GPU VRAM budget declaration (Kyverno Validate, ENFORCE)
# -----------------------------------------------------------------------------
# Closes ADR-0016's deferred gap. The gpumem extended resource makes the
# scheduler VRAM-aware, but only for pods that DECLARE a budget — a pod that
# requests nvidia.com/gpu and nothing else is admitted free, is not counted
# against the seating chart, and is invisible to the gpu-vram-watchdog, which
# only ever considers declaring tenants. On 2026-08-31 four pods were in that
# state (yt-highlights, android-emulator, f1-stream, gpu-pod-exporter).
#
# Audit -> Enforce, 2026-09-04. Audit was the right first step but bought
# nothing here: cluster-wide policy reporting has been off since 2026-06-28
# (the etcd incident), there is no reports controller in the kyverno namespace,
# and `kubectl get clusterpolicyreport` returns "No resources found". So the
# audit verdicts were computed and discarded. The pre-flip review therefore read
# the live pod and workload specs instead, which found three gaps the original
# survey missed:
#
#   1. nvidia/gpu-pod-exporter, a DaemonSet with no declaration -> namespace
#      excluded (see local.gpumem_excluded_namespaces).
#   2. tts/chatterbox-tts -> seated at 5200 MiB in stacks/tts.
#   3. the three ebook2audiobook deployments -> seated at 400 MiB each in
#      stacks/ebook2audiobook.
#
# Both measurements came from gpu_pod_memory_used_bytes over the exporter's full
# 26-week record; the numbers and the method are written up next to each seat.
#
# What Enforce now means: a pod that requests nvidia.com/gpu in a non-excluded
# namespace and declares no gpumem is rejected at admission. Workloads created
# outside this repo are covered too — the proxy-browser pods carry their own
# 384 MiB declaration from the broker (stacks/proxy/files/broker/broker.py:116),
# so they pass. See
# docs/plans/2026-08-31-gpu-vram-admission-and-oom-observability.md.
#
# The deliberately seatless tenants (llama-swap, stremio, yt-highlights) are
# excluded by namespace rather than given seats, which is the disposition the
# bead asked for. Their reasons are on local.gpumem_excluded_namespaces.
resource "kubectl_manifest" "validate_gpumem_declared" {
  yaml_body = templatefile("${path.module}/policies/require-gpumem-declaration.yaml", { exclude = jsonencode(local.gpumem_excluded_namespaces) })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }
}
