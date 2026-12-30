variable "tier" { type = string }
variable "restart_group" {
  type = object({ group = string, class = string, gpu_class = string, hub = bool, ns_labels = map(string), ns_annotations = map(string) })
}

# -----------------------------------------------------------------------------
# Namespace
# -----------------------------------------------------------------------------
resource "kubernetes_namespace" "sealed_secrets" {
  metadata {
    name = "sealed-secrets"
    labels = merge({
      tier = var.tier
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# -----------------------------------------------------------------------------
# Sealed Secrets — encrypts secrets for safe git storage
# https://github.com/bitnami-labs/sealed-secrets
# -----------------------------------------------------------------------------
resource "helm_release" "sealed_secrets" {
  namespace        = kubernetes_namespace.sealed_secrets.metadata[0].name
  create_namespace = false
  name             = "sealed-secrets"
  atomic           = true
  cleanup_on_fail  = true
  timeout          = 300

  # bitnami.github.io (official per the project README) — the old
  # bitnami-labs.github.io Pages repo went 404 (Broadcom's 2025 Bitnami purge)
  # and failed every CI apply with "Error locating chart".
  # 2.20.0 = controller 0.40.0 (2026-10-09). The chart ships its CRD in crds/,
  # so Helm never upgrades it; the 2.18.3 -> 2.20.0 CRD diff is description-only.
  repository = "https://bitnami.github.io/sealed-secrets"
  chart      = "sealed-secrets"
  version    = "2.22.0"

  values = [yamlencode({
    crds = {
      create = true
    }

    priorityClassName = var.restart_group.class

    # After a cold start the disk is slow and liveness alone (about 30 s)
    # killed the controller at 28 s (2026-12-26). The chart's own startup
    # probe checks only the TCP port, so this one uses the liveness handler
    # and gives the controller 10 min; then liveness takes over.
    customStartupProbe = {
      httpGet          = { path = "/healthz", port = "http" }
      periodSeconds    = 10
      timeoutSeconds   = 1
      failureThreshold = 60
    }

    resources = {
      requests = {
        cpu    = "50m"
        memory = "192Mi"
      }
      # After an apiserver blip the controller re-lists every Secret in the
      # cluster, and that spike OOM-killed it at 192Mi (2026-11-03, 11-08) and
      # at 384Mi (2026-12-26 18:54Z, anon-rss 369 MiB). The steady state is
      # 160-230 MiB, but the re-list scales with the cluster's Secrets: 1959
      # of them, 173 MB as JSON on 2026-12-26, 165 MB of it Helm release
      # records. 768Mi covers one full re-list on top of the steady state.
      # traefik's Helm history is capped at 10 to shrink the list.
      limits = {
        memory = "768Mi"
      }
    }
  })]
}
