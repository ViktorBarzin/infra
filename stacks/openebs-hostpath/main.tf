# OpenEBS LocalPV Hostpath, for Woodpecker CI's workspace volumes only.
#
# Woodpecker's Kubernetes backend makes one PVC per workflow and deletes it
# when the workflow ends; it can mount nothing else (docs/architecture/ci-cd.md).
# On local-path each claim started two helper pods, one to make the folder and
# one to delete it: about 24 pod starts an hour on 2026-12-28, each costing
# 25-50 etcd writes and hundreds of writes on a CI node's root disk, all on
# the R730's HDDs. local-path has no mode without them (provisioner.go calls
# createHelperPod unconditionally, v0.0.39).
#
# In node-deployment mode (chart >= 4.5.0) the provisioner is a DaemonSet. The
# pod on the node the claim was scheduled to makes the folder with mkdir and
# removes it with rm -rf in its own container, through a host mount at
# /host/<base path>; the other pods ignore the claim. No helper pod starts. The
# chart mounts the node's whole / there; the post-renderer below narrows it to
# the base path. The volume is a
# `local` PV pinned to that node, so later steps follow the first pod there,
# as on local-path.
#
# Scope: the StorageClass `ci-scratch` and the DaemonSet run on the CI nodes
# only (label woodpecker.viktorbarzin.me/ci-node=true, set by
# stacks/woodpecker local.ci_nodes). local-path stays the default class and
# keeps the Maintenance window's Twin volumes. A node added to local.ci_nodes
# gets the DaemonSet pod and the class with the label, nothing else.
#
# Upstream: https://github.com/openebs/dynamic-localpv-provisioner
# Plan: docs/plans/2026-12-27-iops-ci-programme.md, unit 5.

locals {
  ci_node_label = "woodpecker.viktorbarzin.me/ci-node"
  # Next to local-path's /opt/local-path-provisioner, on the node's root disk.
  base_path = "/opt/ci-scratch"
}

resource "kubernetes_namespace_v1" "openebs_hostpath" {
  metadata {
    name = "openebs-hostpath"
    labels = {
      tier = local.tiers.cluster
      # Group 1 for its priority class: the pod has to fit on CI nodes full
      # of `ci` (300000) step pods, and nice-to-have (100000) never preempts.
      # It requests 10m and 32Mi, and depends on nothing.
      "restart-group" = "1-critical"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "helm_release" "openebs_hostpath" {
  namespace        = kubernetes_namespace_v1.openebs_hostpath.metadata[0].name
  create_namespace = false
  name             = "openebs-hostpath"
  atomic           = true
  cleanup_on_fail  = true

  repository = "https://openebs.github.io/dynamic-localpv-provisioner"
  chart      = "localpv-provisioner"
  # 4.6.0 (2026-08-19, image openebs/provisioner-localpv:4.6.0) fixes the
  # node-mode per-node race (#359, #367) that 4.5.x has.
  version = "4.6.0"

  values = [yamlencode({
    # Default true: sends install and daily ping events to Google Analytics
    # and, in node mode, renews a Lease to elect the sender.
    analytics = { enabled = false }

    # The chart adds NoExecute tolerations of 5 s for not-ready and
    # unreachable, so a node blip would evict the pod. A DaemonSet pod keeps
    # the DaemonSet controller's own tolerations without them.
    earlyEvictionTolerations = []

    localpv = {
      nodeDeployment = { enabled = true }
      # Privileges are needed only for XFS or ext4 project quotas, which are
      # off. mkdir and rm -rf on the host mount work as root without them.
      # No Kyverno or Pod Security exemption is needed: no policy here denies
      # a hostPath volume, and the namespace carries no Pod Security labels.
      privileged = false
      basePath   = local.base_path
      nodeSelector = {
        (local.ci_node_label) = "true"
      }
      resources = {
        requests = { cpu = "10m", memory = "32Mi" }
        limits   = { memory = "128Mi" }
      }
    }

    hostpathClass = {
      name          = "ci-scratch"
      reclaimPolicy = "Delete"
      basePath      = local.base_path
      # The scheduler places a pod with a ci-scratch claim on a CI node only,
      # where a provisioner pod runs. Without it a claim scheduled elsewhere
      # would wait Pending forever.
      allowedTopologies = [{
        matchLabelExpressions = [{
          key    = local.ci_node_label
          values = ["true"]
        }]
      }]
    }
  })]

  # The chart mounts the node's whole / read-write at /host and has no setting
  # for it. The pod only touches /host/<base path>, so the post-renderer mounts
  # just the base path there (files/host-mount-postrender.sh, which fails if
  # the chart stops rendering that mount; tests/openebs-host-mount-postrender.test.sh).
  postrender = {
    binary_path = "${path.module}/files/host-mount-postrender.sh"
    args        = [local.base_path]
  }
}
