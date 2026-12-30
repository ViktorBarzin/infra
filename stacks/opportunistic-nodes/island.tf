# The Island for a Maintenance window (ADR-0053, specs/005-maintenance-window).
# During a window the Moved apps run as Twins on dell-worker, next to
# island-postgres, island-garage, island-proxy and the tunnel connectors.
#
# Terraform owns only the namespace. The `homelab maintenance start` command
# creates the objects inside the namespace, and `end` deletes them. Do not
# add those objects here. Island services and Twins set no priority class:
# Kyverno gives each pod its namespace's restart-group class (ADR-0066).

locals {
  # Group 1, so Kyverno gives every Island pod the critical class (ADR-0066,
  # spec 005 island.services). A Twin gets the class of its own namespace, so
  # a critical Twin cannot preempt an Island service.
  rg_island = local.restart_groups.critical
}

resource "kubernetes_namespace" "island" {
  metadata {
    name = "island"
    labels = merge({
      tier = local.tiers.cluster
    }, local.rg_island.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}
