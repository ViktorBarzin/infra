variable "tier" { type = string }

# -----------------------------------------------------------------------------
# Namespace
# -----------------------------------------------------------------------------
resource "kubernetes_namespace" "cnpg_system" {
  metadata {
    name = "cnpg-system"
    labels = {
      tier            = var.tier
      "restart-group" = "1-critical"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# -----------------------------------------------------------------------------
# CloudNativePG Operator — manages PostgreSQL clusters via CRDs
# https://cloudnative-pg.io/
# -----------------------------------------------------------------------------
resource "helm_release" "cnpg" {
  namespace        = kubernetes_namespace.cnpg_system.metadata[0].name
  create_namespace = false
  name             = "cnpg"
  atomic           = true
  cleanup_on_fail  = true
  timeout          = 300

  repository = "https://cloudnative-pg.github.io/charts"
  chart      = "cloudnative-pg"
  # 0.27.1 (operator 1.28.1) -> 0.29.1 (operator 1.30.1), 2026-10-12. Direct
  # jump: upstream lists no required intermediate release, and the only 1.29
  # chart (0.28.3, operator 1.29.1) lacks the June CVE fixes. CRDs are chart
  # templates (crds.create), so helm upgrades them; 0.29 adds DatabaseRole.
  version = "0.29.2"

  values = [yamlencode({
    crds = {
      create = true
    }

    # One replica with no leader election. With leader election the leader
    # renewed the Lease db9c8771.cnpg.io every 2 s, 0.49 etcd writes/s (12% of
    # the apiserver's writes on 2026-12-27), and the controller has no flag for
    # the retry period: 1.30.x, 1.31.0 and main expose only
    # --leader-lease-duration and --leader-renew-deadline, and leave
    # controller-runtime's 2 s default (internal/cmd/manager/controller/cmd.go).
    # The chart always passes --leader-elect; the flag parser keeps the last
    # value, so --leader-elect=false below turns it off. Without leader
    # election two pods must never reconcile at once: one replica, and Recreate
    # so a rollout stops the old pod before it starts the new one.
    #
    # Cost: the admission webhooks run in this pod, so Cluster creates and
    # updates fail while it moves (about 30 s on a drain, up to about 7 min if
    # its node dies without a drain). Running Postgres instances, failover
    # inside an instance and WAL archiving do not need the operator. This
    # undoes the 2 replicas of 2026-12-27 (a restore test failed on 2026-12-26
    # while the single pod's node rebooted). Viktor chose the etcd saving on
    # 2026-12-29 (docs/research/2026-12-27-r730-iops-baseline/etcd-cuts.md,
    # item 2). Two replicas need an upstream retry-period flag first.
    replicaCount   = 1
    updateStrategy = { type = "Recreate" }
    additionalArgs = ["--leader-elect=false"]

    resources = {
      requests = {
        cpu    = "100m"
        memory = "256Mi"
      }
      limits = {
        memory = "256Mi"
      }
    }

    # Tune webhook-cert renewal threshold. CNPG default is 7 days remaining,
    # which leaves no buffer when the cluster-health check (#22) flags
    # certs at <30d. Bump to 30 days so the operator rotates well before
    # external monitoring notices. Cert lifetime stays at chart default 90d.
    #
    # ENABLE_INSTANCE_MANAGER_INPLACE_UPDATES: on an operator upgrade, push the
    # new instance manager binary into each running Postgres pod (re-exec,
    # postmaster adopted) instead of the default rolling update. pg-cluster runs
    # primaryUpdateStrategy=unsupervised + primaryUpdateMethod=restart, so the
    # default path would delete and recreate every instance, the primary
    # included, with a write outage on the DB that holds Terraform state and
    # Woodpecker. This is operator config only; the Cluster spec is unchanged.
    config = {
      data = {
        EXPIRING_CHECK_THRESHOLD                = "30"
        ENABLE_INSTANCE_MANAGER_INPLACE_UPDATES = "true"
      }
    }
  })]
}

# NOTE: local-path-provisioner is already installed in the cluster
# (via cloud-init template) with StorageClass "local-path" (default).
# ReclaimPolicy is "Delete" — for CNPG clusters, set
# .spec.storage.pvcTemplate.storageClassName = "local-path" in the
# Cluster CR. CNPG handles PVC lifecycle independently.
