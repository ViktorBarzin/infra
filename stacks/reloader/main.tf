locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "crowdsec" {
  metadata {
    name = "reloader"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}
resource "helm_release" "reloader" {
  namespace        = kubernetes_namespace.crowdsec.metadata[0].name
  create_namespace = false
  name             = "reloader"
  atomic           = true
  cleanup_on_fail  = true

  repository = "https://stakater.github.io/stakater-charts"
  chart      = "reloader"
  # Pinned 2026-10-09. Unpinned, every apply pulled the newest chart, including
  # a future 3.x once it leaves beta, and a rollback had no version to go back to.
  version = "2.2.21"

  # Reload via a pod-template ANNOTATION instead of an injected env var.
  #
  # The chart default ("default") makes Reloader inject an env var named
  # STAKATER_<RESOURCE>_SECRET, holding a hash of the watched Secret, into the
  # container's env list. Terraform does not model that env var, so it planned to
  # remove it — and because a Kubernetes env list is ORDERED, the plan then
  # rendered as a cascade of apparent renames while every later variable shifted
  # position, e.g. on stacks/health:
  #     ~ name = "STAKATER_HEALTH_DB_SECRETS_SECRET" -> "DATABASE_URL"
  #     ~ name = "DATABASE_URL" -> "SECRET_KEY"
  # It reads like a wholesale rewrite but is one injected element. Measured
  # 2026-08-14: 33 deployments across 23 namespaces, making this the second
  # largest contributor to the 118-stack DriftStacksMany run after the lost TLS
  # cert.
  #
  # `annotations` keeps the behaviour that matters — a rotated Secret still
  # triggers a rolling restart, which the 7-day Vault DB-credential rotation
  # depends on (apps that read their password only at startup would otherwise
  # keep the stale one). It moves the marker to the pod template annotation
  # `reloader.stakater.com/last-reloaded-from`, which Terraform does not manage.
  #
  # ignore_changes was rejected as the alternative: Terraform cannot ignore a
  # single element of a list, so suppressing this would mean ignoring the whole
  # `env` block and giving up Terraform management of environment variables.
  #
  # ONE-TIME COST: removing the env vars is a pod-spec change, so all 33
  # deployments roll once when this applies. Revert = drop this `values` block.
  values = [yamlencode({
    reloader = {
      reloadStrategy = "annotations"
      # Declared 2026-09-06 after an OOM kill at 16:49Z. Before this the chart
      # set no resources at all, so the pod inherited the tier-defaults
      # LimitRange default of 256Mi — and reached 253 MiB against it, measured
      # at 5-minute resolution over 7 days. An inherited default is not a
      # sizing decision, it is the absence of one, which is why this is now
      # explicit. 512Mi is under the namespace ceiling of 4Gi. Request stays at
      # the LimitRange default of 64Mi: limits do not reserve, and the cluster
      # is short of schedulable requests, not of memory.
      deployment = {
        priorityClassName = local.rg.class
        resources = {
          limits   = { memory = "512Mi" }
          requests = { memory = "64Mi" }
        }
      }
    }
  })]
}
