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

# -----------------------------------------------------------------------------
# Namespace
# -----------------------------------------------------------------------------
resource "kubernetes_namespace" "cnpg_system" {
  metadata {
    name = "cnpg-system"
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

    # The pods' class, from the namespace's restart group, so a pod made at
    # boot while Kyverno is down still carries it.
    priorityClassName = var.restart_group.class

    # Up to 10 min to start. The chart's 30 s startup budget (6 x 5 s) killed
    # the manager at 28 s twice while the disks were slow after a Cold start
    # (2026-12-26). Liveness starts once this passes.
    webhook = {
      startupProbe = {
        periodSeconds    = 10
        failureThreshold = 60
      }
    }

    # Two replicas, one per node. The chart always passes --leader-elect, so
    # one pod reconciles and the other waits for the lease. Both serve the
    # admission webhooks behind the Service, so a Cluster create still passes
    # while one node reboots. On 2026-12-26 the single pod was on a rebooting
    # k8s-node5, the webhook refused a Cluster create and a restore test
    # failed. The spread is hard (DoNotSchedule): 6 nodes leave room for a
    # rollout's extra pod.
    # Kept on purpose over the etcd saving (Viktor, 2026-12-29): the leader
    # renews the Lease db9c8771.cnpg.io every 2 s, about 0.49 etcd writes/s,
    # and the controller has no flag for that interval (1.30.x, 1.31.0, main).
    # Failover must never wait for a single operator pod to move. Do not turn
    # leader election off or drop to one replica to save those writes.
    replicaCount = 2
    topologySpreadConstraints = [{
      maxSkew           = 1
      topologyKey       = "kubernetes.io/hostname"
      whenUnsatisfiable = "DoNotSchedule"
      labelSelector = {
        matchLabels = {
          "app.kubernetes.io/name"     = "cloudnative-pg"
          "app.kubernetes.io/instance" = "cnpg"
        }
      }
    }]

    # Longer leader election, same reasoning as the control plane in
    # stacks/rbac/modules/rbac/leader-election-tuning.tf. With the defaults
    # (lease 15s, renew deadline 10s) the lease client's request timeout is
    # renew/2 = 5s, and a slow etcd write turns into
    #   Put .../leases/db9c8771.cnpg.io?timeout=5s: context deadline exceeded
    # then "leader election lost" and exit 1. Measured 2026-10-15: 67 restarts
    # in 2d13h on operator 1.30.1 (about 21 in the last 24h). These are the
    # only two knobs the 1.30 controller exposes (internal/cmd/manager/
    # controller/cmd.go); the retry period stays at controller-runtime's 2s,
    # which keeps 45 > 2 * 1.2. Cost: when the leader dies the standby replica
    # can wait up to 60s for the lease before it reconciles. Running Postgres
    # instances do not depend on the operator being up. Changing these args
    # restarts only the operator pods.
    additionalArgs = [
      "--leader-lease-duration=60",
      "--leader-renew-deadline=45",
    ]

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
