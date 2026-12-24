# The Island for a Maintenance window (ADR-0053, specs/005-maintenance-window).
# During a window the Moved apps run as Twins on dell-worker, next to
# island-postgres, island-garage, island-proxy and the tunnel connectors.
#
# Terraform owns only the namespace and the priority classes below. The
# `homelab maintenance start` command creates the objects inside the
# namespace, and `end` deletes them. Do not add those objects here.

resource "kubernetes_namespace" "island" {
  metadata {
    name = "island"
    labels = {
      tier            = local.tiers.cluster
      "restart-group" = "4-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Island services use this class. Twins use their Island tier's class:
# maintenance-user-facing or maintenance-internal below (spec 005
# tier.classes). All three sit above gpu-workload-first (1300000), so a GPU
# pod on dell-worker gives way, and far below the system-* classes (about 2e9).
resource "kubernetes_priority_class" "maintenance_island" {
  metadata {
    name = "maintenance-island"
  }
  value             = 1500000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "Island services on dell-worker during a Maintenance window, above GPU workloads and below system classes"
}

resource "kubernetes_priority_class" "maintenance_user_facing" {
  metadata {
    name = "maintenance-user-facing"
  }
  value             = 1450000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "User-facing Twins on dell-worker during a Maintenance window, below Island services and above internal Twins"
}

resource "kubernetes_priority_class" "maintenance_internal" {
  metadata {
    name = "maintenance-internal"
  }
  value             = 1400000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "Internal Twins on dell-worker during a Maintenance window, below user-facing Twins and above GPU workloads"
}
