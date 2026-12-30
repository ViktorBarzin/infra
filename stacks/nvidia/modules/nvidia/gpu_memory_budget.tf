# =============================================================================
# GPU VRAM protection — scheduler extended-resource budget + runtime watchdog
# =============================================================================
# See docs/adr/0016-gpu-vram-extended-resource-budget.md. The T4 is time-sliced
# (nvidia.com/gpu = a scheduling turn, NOT memory), so the scheduler is blind to
# VRAM and tenants can overallocate the card (post-mortem 2026-06-02: immich-ml's
# onnxruntime arena 2->10.7 GiB starved llama-swap). MIG is impossible on Turing;
# HAMi/MPS were rejected (ADR-0016). Instead, two repo-native layers, NO
# device-plugin/driver change, time-slicing untouched:
#   1. Budget  — advertise a node extended resource `viktorbarzin.me/gpumem`;
#                each GPU tenant declares resources.limits gpumem; the scheduler
#                refuses to co-schedule past the card (overflow -> Pending).
#   2. Watchdog — when ACTUAL free VRAM < floor, recycle the biggest tenant that
#                is OVER its declared budget (contract enforcement; the teeth the
#                schedule-time budget lacks).
# =============================================================================

variable "gpumem_resource" {
  type        = string
  default     = "viktorbarzin.me/gpumem"
  description = "Custom node extended-resource name advertised for GPU memory budgeting (integer MiB)."
}

# 14000 -> 14200 on 2026-09-26 so f1-stream can declare 2048: a 4K HDR replay
# ladder measured 1707 MiB against its 1200, and the watchdog recycled the pod
# mid-build. Viktor chose this over CPU decode for HDR, knowing it narrows the
# unallocated slack the watchdog's 1536 MiB free floor leans on.
#
# 14200 -> 15000 on 2026-10-10 so f1-stream can declare 2848 for Early copies
# of 4K HDR replays (f1-stream ADR-0024): one measured 1782 MiB on the T4, and
# with the pod's live transcodes that crossed 2048. Seats already totalled
# 14148. This leaves ~360 MiB of driver slack rather than ~1.4 GiB, and while an
# HDR Early copy runs, free VRAM can drop under the 1536 floor, in which case
# the watchdog recycles the largest seatless tenant (llama-swap). Viktor chose
# this with that trade-off stated.
variable "gpumem_total_mib" {
  type        = number
  default     = 15000
  description = "Schedulable GPU-memory budget advertised on the GPU node = ~15360 MiB physical minus ~1.4 GiB driver/CUDA-context/exporter slack. Sum of all tenants' declared gpumem must stay <= this."
}

variable "gpumem_pci_device_id" {
  type        = string
  default     = "1eb8"
  description = "PCI device ID (vendor 10de) of the card gpumem_total_mib is sized for, the Tesla T4. Only a node holding this card advertises the budget."
}

variable "watchdog_gpu_total_mib" {
  type        = number
  default     = 15360
  description = "PHYSICAL T4 framebuffer (MiB). The watchdog computes free = this - sum(gpu_pod_memory_used_bytes); distinct from gpumem_total_mib (the scheduler budget)."
}

variable "watchdog_floor_mib" {
  type        = number
  default     = 1536
  description = "The watchdog acts only when actual free VRAM drops below this floor (genuine pressure), so a tenant may burst into real slack without being recycled."
}

variable "watchdog_dry_run" {
  type        = bool
  default     = false
  description = "When true the watchdog logs the recycle it WOULD do but does not delete the pod. Shipped true for the observe-then-enforce period; flipped to false 2026-08-31 after 60 days of correct dry-run decisions (see docs/plans/2026-08-31-gpu-vram-admission-and-oom-observability.md)."
}

variable "watchdog_cuda_oom_alertname" {
  type        = string
  default     = "GpuCudaOom"
  description = "Loki-ruler alert the watchdog reads from Alertmanager as its contention signal for SEATLESS tenants. llama-swap declares no gpumem by design and frigate fails inside a running pod, so neither ever appears as Pending; this is how their starvation becomes visible to the guard."
}

# Alertmanager's ClusterIP, for the same reason EXPORTER_URL is an IP: cluster
# DNS does not resolve from the nvidia namespace (2026-07-06), so the watchdog
# cannot reach prometheus-alertmanager.monitoring.svc by name. Read the live
# Service rather than hardcoding, so a re-created Service is picked up on the
# next apply.
data "kubernetes_service" "alertmanager" {
  metadata {
    name      = "prometheus-alertmanager"
    namespace = "monitoring"
  }
}

locals {
  alertmanager_alerts_url = format(
    "http://%s:%s/api/v2/alerts",
    data.kubernetes_service.alertmanager.spec[0].cluster_ip,
    data.kubernetes_service.alertmanager.spec[0].port[0].port,
  )
}

# --- 1. Advertise the extended resource through NFD ---------------------------
# Node Feature Discovery (deployed by the GPU operator chart) owns the
# capacity: nfd-master applies this rule's extendedResources to node status
# whenever the node's NodeFeature object changes (a new nfd-worker pod, so a
# new or re-registered node, writes it within a minute), on any change to the
# rule, and on its own resync (1 h). The kubelet keeps a foreign extended
# resource across restarts, but zeroes it when its device-manager checkpoint is
# gone and drops it with a deleted Node object; NFD writes it back in both
# cases. The rule matches the T4 by PCI ID, because the budget below is sized
# for that card: a different card gets no seats until it is budgeted.
resource "kubernetes_manifest" "gpumem_node_feature_rule" {
  manifest = {
    apiVersion = "nfd.k8s-sigs.io/v1alpha1"
    kind       = "NodeFeatureRule"
    metadata   = { name = "gpumem-budget" }
    spec = {
      rules = [{
        name              = "gpumem budget on a Tesla T4"
        extendedResources = { (var.gpumem_resource) = tostring(var.gpumem_total_mib) }
        matchFeatures = [{
          feature = "pci.device"
          matchExpressions = {
            vendor = { op = "In", value = ["10de"] }
            device = { op = "In", value = [var.gpumem_pci_device_id] }
          }
        }]
      }]
    }
  }
  depends_on = [helm_release.nvidia-gpu-operator]
}

# --- 2. Watchdog: recycle the biggest over-budget tenant under VRAM pressure --
resource "kubernetes_config_map" "gpu_vram_watchdog_script" {
  metadata {
    name      = "gpu-vram-watchdog-script"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
  }
  data = {
    # watchdog.py is extracted to a real file (infra#80 workstream C) so its pure
    # logic (parse_gpumem_quantity, select_offender) is unit-tested
    # (watchdog_test.py). This is what fixes the int("5k") quantity-parse bug that
    # silently dropped round-thousand tenants (llama-swap "5k", immich-worker "3k")
    # from the watchdog offender set. Deployed code == tested code.
    "watchdog.py" = file("${path.module}/watchdog.py")
  }
}

resource "kubernetes_service_account" "gpu_vram_watchdog" {
  metadata {
    name      = "gpu-vram-watchdog"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
  }
}

resource "kubernetes_cluster_role" "gpu_vram_watchdog" {
  metadata { name = "gpu-vram-watchdog" }
  rule {
    # find the GPU node — GET /api/v1/nodes?labelSelector=nvidia.com/gpu.present=true
    # (first api() call every tick; missing since ADR-0016, masked by the broken DNS)
    api_groups = [""]
    resources  = ["nodes"]
    verbs      = ["get", "list"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }
  # delete = the recycle. Broad (cluster-wide) but the script only ever targets
  # a GPU-node pod that is over its declared gpumem budget under VRAM pressure.
  # Far less privileged than existing cluster-admin tooling (woodpecker-agent).
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["delete"]
  }
}

resource "kubernetes_cluster_role_binding" "gpu_vram_watchdog" {
  metadata { name = "gpu-vram-watchdog" }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.gpu_vram_watchdog.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.gpu_vram_watchdog.metadata[0].name
    namespace = kubernetes_namespace.nvidia.metadata[0].name
  }
}

# Long-running Deployment with an internal sleep loop (NOT an every-minute
# CronJob) to avoid etcd pod-churn — one pod, the gpu-pod-exporter pattern.
resource "kubernetes_deployment" "gpu_vram_watchdog" {
  metadata {
    name      = "gpu-vram-watchdog"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
    labels    = { app = "gpu-vram-watchdog", tier = var.tier }
  }
  spec {
    replicas = 1
    selector { match_labels = { app = "gpu-vram-watchdog" } }
    strategy { type = "Recreate" }
    template {
      metadata { labels = { app = "gpu-vram-watchdog" } }
      spec {
        priority_class_name  = var.restart_group.class
        service_account_name = kubernetes_service_account.gpu_vram_watchdog.metadata[0].name
        container {
          name    = "watchdog"
          image   = "library/python:3.15.3-alpine"
          command = ["python3", "/scripts/watchdog.py"]
          env {
            name  = "GPUMEM_RESOURCE"
            value = var.gpumem_resource
          }
          env {
            name  = "GPU_TOTAL_MIB"
            value = tostring(var.watchdog_gpu_total_mib)
          }
          env {
            name  = "FLOOR_MIB"
            value = tostring(var.watchdog_floor_mib)
          }
          env {
            name  = "DRY_RUN"
            value = tostring(var.watchdog_dry_run)
          }
          env {
            # Same broken nvidia-ns DNS as K8S above — target the exporter by its
            # stable ClusterIP instead of the DNS name the script defaults to, so
            # scrape_used_mib() works (per-pod VRAM attribution) without resolution.
            name  = "EXPORTER_URL"
            value = "http://${kubernetes_service.gpu_pod_exporter.spec[0].cluster_ip}:80/metrics"
          }
          env {
            # Contention signal for seatless tenants, by ClusterIP for the same
            # DNS reason. A read failure here degrades the guard to the
            # emergency floor rather than assuming the card is calm.
            name  = "ALERTMANAGER_URL"
            value = local.alertmanager_alerts_url
          }
          env {
            name  = "CUDA_OOM_ALERTNAME"
            value = var.watchdog_cuda_oom_alertname
          }
          volume_mount {
            name       = "script"
            mount_path = "/scripts"
            read_only  = true
          }
          resources {
            requests = { cpu = "10m", memory = "96Mi" }
            limits   = { memory = "128Mi" }
          }
        }
        volume {
          name = "script"
          config_map {
            name         = kubernetes_config_map.gpu_vram_watchdog_script.metadata[0].name
            default_mode = "0755"
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_cluster_role_binding.gpu_vram_watchdog]
}
