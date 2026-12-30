variable "tier" { type = string }
variable "restart_group" {
  type = object({ group = string, class = string, gpu_class = string, hub = bool, ns_labels = map(string), ns_annotations = map(string) })
}

resource "kubernetes_namespace" "pvc_autoresizer" {
  metadata {
    name = "pvc-autoresizer"
    labels = merge({
      tier = var.tier
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Approved workaround (Viktor, 2026-12-29) for upstream
# topolvm/pvc-autoresizer#418: our build of the release with that pull
# request's leader-election flags (images/pvc-autoresizer). The release
# hardcodes leader election, so its leader renewed the Lease
# 49e22f61.topolvm.io every 2 s: about 0.49 etcd writes/s, and a restart
# whenever etcd was slow enough to cost the lease.
# Removal: switch back to the official image (ghcr.io/topolvm/pvc-autoresizer)
# once a release includes the leader-election flags, keeping
# --leader-election=false and one replica.
locals {
  image      = "ghcr.io/viktorbarzin/pvc-autoresizer:0.23.0@sha256:b0f25efaf4e439f6cac18a2256b84fb73006efc06347af45d2350c367128d0c4"
  image_repo = split(":", local.image)[0]
}

resource "helm_release" "pvc_autoresizer" {
  namespace        = kubernetes_namespace.pvc_autoresizer.metadata[0].name
  create_namespace = false
  name             = "pvc-autoresizer"
  atomic           = true
  cleanup_on_fail  = true
  timeout          = 300

  repository = "https://topolvm.github.io/pvc-autoresizer"
  chart      = "pvc-autoresizer"
  version    = "0.22.0"

  values = [yamlencode({
    image = {
      repository = local.image_repo
      reference  = trimprefix(local.image, "${local.image_repo}:")
    }
    controller = {
      # One replica with no leader election. Nothing needs a standby: the
      # webhook is off and the loop resizes every 10 min. A rollout briefly
      # runs the old and new pod side by side (the chart has no strategy
      # value), but the new pod's first pass waits one interval, so two passes
      # never overlap. With one replica the chart's PodDisruptionBudget
      # (minAvailable 1) would block every node drain.
      replicas            = 1
      podDisruptionBudget = { enabled = false }
      priorityClassName   = var.restart_group.class
      args = {
        prometheusURL  = "http://prometheus-server.monitoring.svc.cluster.local:80"
        interval       = "10m"
        additionalArgs = ["--leader-election=false"]
      }
      resources = {
        requests = {
          memory = "64Mi"
          cpu    = "10m"
        }
        limits = {
          memory = "128Mi"
        }
      }
    }
    webhook = {
      certificate = {
        generate = true
      }
      pvcMutatingWebhook = {
        enabled = false
      }
    }
  })]
}
