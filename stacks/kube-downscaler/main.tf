# GoKubeDownscaler holds apps at 0 after a Cold start, so they come back in
# waves instead of all at once (ADR-0058, ADR-0068, specs/014-cold-start).
# The Cold-start controller annotates the namespaces of restart groups 2 and 3
# with `downscaler/force-downtime: until <time>`; the operator scales their
# Deployments, StatefulSets and CronJobs to 0 and records each count in
# `downscaler/original-replicas`. The controller removes the annotations in
# dependency order, and the operator restores the counts.
#
# --default-uptime=always is load-bearing: in 1.4.4, removing force-downtime
# with no uptime set restores nothing ("scaling is not set by any scope").
# With uptime always on, an expired or removed hold scales workloads back up,
# and workloads without a record are left alone (operator.inert).
locals {
  rg = local.restart_groups.critical # the one place the group is chosen
}

resource "kubernetes_namespace_v1" "kube_downscaler" {
  metadata {
    name = "kube-downscaler"
    labels = merge({
      tier = local.tiers.cluster
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "helm_release" "kube_downscaler" {
  namespace        = kubernetes_namespace_v1.kube_downscaler.metadata[0].name
  create_namespace = false
  name             = "go-kube-downscaler"
  atomic           = true
  cleanup_on_fail  = true

  repository = "oci://ghcr.io/caas-team/charts"
  chart      = "go-kube-downscaler"
  version    = "1.4.4"

  values = [yamlencode({
    includedResources = ["deployments", "statefulsets", "cronjobs"]
    # Cloud owns p-* namespaces, and its admission policy refuses an edge
    # Deployment at 0, so they are never held.
    excludedNamespaces = ["kube-system", "kube-downscaler", "^p-"]
    arguments = [
      "--default-uptime=always",
      # Default 15 min would skip workloads created shortly before a hold.
      "--grace-period=0s",
    ]
    # The pod's class, from the namespace's restart group, so a pod made at
    # boot while Kyverno is down still carries it.
    priorityClassName = local.rg.class
    resources = {
      requests = { cpu = "20m", memory = "64Mi" }
      limits   = { memory = "256Mi" }
    }
    # The chart allows 3 x 3 s to start. During a boot storm the API server
    # answers slowly, so give it 2 min before kubelet restarts it.
    healthProbes = {
      startupProbe = { failureThreshold = 40 }
    }
  })]
}
