# The Island for a Maintenance window (ADR-0053, specs/005-maintenance-window).
# During a window the Moved apps run as Twins on dell-worker, next to
# island-postgres, island-garage, island-proxy and the tunnel connectors.
#
# Terraform owns only the namespace and the old priority classes below. The
# `homelab maintenance start` command creates the objects inside the
# namespace, and `end` deletes them. Do not add those objects here.

resource "kubernetes_namespace" "island" {
  metadata {
    name = "island"
    labels = {
      tier            = local.tiers.cluster
      # Group 1, so Kyverno gives every Island pod the critical class
      # (ADR-0066, spec 005 island.services). A Twin gets the class of its
      # own namespace, so a critical Twin cannot preempt an Island service.
      "restart-group" = "1-critical"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# These three classes are unused. Island services and Twins set no class,
# and Kyverno gives each pod its namespace's restart-group class (ADR-0066).
# They stay until step 7 of docs/plans/2026-12-27-priority-follows-restart-group.md
# deletes every old class, because a window started by an older homelab
# binary still names them.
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
