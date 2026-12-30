variable "tls_secret_name" {}
variable "tier" { type = string }
# The namespace's entry of local.restart_groups (root terragrunt.hcl): its
# restart-group label and its pods' PriorityClass.
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}

resource "kubernetes_namespace" "metrics-server" {
  metadata {
    name = "metrics-server"
    labels = merge({
      tier = var.tier
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "helm_release" "metrics-server" {
  namespace        = kubernetes_namespace.metrics-server.metadata[0].name
  create_namespace = false
  name             = "metrics-server"
  atomic           = true
  cleanup_on_fail  = true

  repository = "https://kubernetes-sigs.github.io/metrics-server/"
  chart      = "metrics-server"
  version    = "3.14.0"

  # The chart's own class, system-cluster-critical, stays: the validator
  # allows system-* classes.
  values = [templatefile("${path.module}/values.yaml", {})]
}
