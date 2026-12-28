variable "tier" { type = string }
variable "nfs_server" { type = string }

resource "kubernetes_namespace" "nfs_csi" {
  metadata {
    name = "nfs-csi"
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

resource "helm_release" "nfs_csi_driver" {
  namespace        = kubernetes_namespace.nfs_csi.metadata[0].name
  create_namespace = false
  name             = "csi-driver-nfs"
  atomic           = true
  cleanup_on_fail  = true
  # 600s so atomic=true does not roll back in the middle of the 6-node
  # DaemonSet rollout (maxUnavailable 1).
  timeout = 600

  repository = "https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts"
  chart      = "csi-driver-nfs"
  # Pinned 2026-05-17. Keel polled and rolled csi-driver-nfs 4.13.1 → 4.13.2,
  # which broke the cluster:
  #   * Controller pods ended up on k8s-master because the new chart removed
  #     control-plane exclusion from the default node selector.
  #   * Two controller replicas on the same node fought over hostNetwork ports
  #     19809 (node-driver-registrar) and 29653 (liveness-probe). One replica
  #     CrashLoopBackOff'd with `bind: address already in use`.
  #   * Rolling back live (helm rollback) left zombie containerd containers
  #     holding the ports — only a kubelet restart cleared them.
  # Keel is retired (2026-10 Renovate cutover); Renovate proposes chart bumps
  # against this pin, one commit at a time, through the CI verify rails.
  #
  # Correction (2026-10-09): helm history never held chart 4.13.2. The May
  # incident was a Keel image rollout, and chart 4.13.1 already defaults
  # controller affinity/nodeSelector to empty, so the affinity below is what
  # keeps the controllers off master in every chart version.
  #
  # Bumped 4.13.1 -> 4.13.4 on 2026-10-09 (unattended upgrade run). Rendered
  # diff is image tags only (provisioner v6.3.0, resizer v2.2.0, snapshotter
  # v8.6.0, livenessprobe v2.19.0, registrar v2.17.0, nfsplugin v4.13.4), plus
  # registrar --timeout=60s, revisionHistoryLimit 10, and the GA feature gate
  # HonorPVReclaimPolicy dropped. Keel had already drifted the live images to
  # nfsplugin v4.13.4 / provisioner v6.1.1 on 2026-07-01; this brings helm in
  # line. Chart 4.13.5 was not in the helm index yet on this date.
  version = "4.13.6"

  values = [yamlencode({
    controller = {
      replicas = 2
      # Required to coexist with the v4.13.1 chart on a 1-master + 4-worker
      # cluster:
      #   * podAntiAffinity forces the 2 controller replicas onto DIFFERENT
      #     hosts (host network ports 19809/29653 are per-host).
      #   * nodeAffinity excludes the control-plane node entirely so the
      #     scheduler can't pick master when a worker is briefly NotReady.
      # Without these, Kubernetes can schedule both replicas on the same node
      # (port conflict) or on master itself (which already runs the DaemonSet
      # pod and would conflict with it).
      affinity = {
        nodeAffinity = {
          requiredDuringSchedulingIgnoredDuringExecution = {
            nodeSelectorTerms = [{
              matchExpressions = [{
                key      = "node-role.kubernetes.io/control-plane"
                operator = "DoesNotExist"
              }]
            }]
          }
        }
        podAntiAffinity = {
          requiredDuringSchedulingIgnoredDuringExecution = [{
            labelSelector = {
              matchLabels = {
                app = "csi-nfs-controller"
              }
            }
            topologyKey = "kubernetes.io/hostname"
          }]
        }
      }
      livenessProbe = {
        httpPort = 29653
      }
      resources = {
        csiProvisioner = {
          requests = { cpu = "10m", memory = "128Mi" }
          limits   = { memory = "128Mi" }
        }
        csiResizer = {
          requests = { cpu = "10m", memory = "128Mi" }
          limits   = { memory = "128Mi" }
        }
        csiSnapshotter = {
          requests = { cpu = "10m", memory = "128Mi" }
          limits   = { memory = "128Mi" }
        }
        nfs = {
          requests = { cpu = "10m", memory = "128Mi" }
          limits   = { memory = "128Mi" }
        }
        livenessProbe = {
          requests = { cpu = "10m", memory = "64Mi" }
          limits   = { memory = "64Mi" }
        }
      }
    }
    node = {
      # csi-nfs-node runs on all 7 nodes, and if it dies every NFS mount on
      # that node breaks, so each value keeps at least 1.5x the measured max.
      # Working-set max per container on 2026-12-28 (30 days / 90 days, the
      # window includes node drains): nfs 53 / 56 MiB, liveness-probe 32 /
      # 32 MiB, node-driver-registrar 35 / 35 MiB. Was 128/64/64 MiB; the trim
      # frees 56 MiB per pod, 392 MiB across the cluster.
      resources = {
        nfs = {
          requests = { cpu = "10m", memory = "88Mi" }
          limits   = { memory = "88Mi" }
        }
        livenessProbe = {
          requests = { cpu = "10m", memory = "56Mi" }
          limits   = { memory = "56Mi" }
        }
        nodeDriverRegistrar = {
          requests = { cpu = "10m", memory = "56Mi" }
          limits   = { memory = "56Mi" }
        }
      }
    }
    storageClass = {
      create = false
    }
  })]

  # Slower leader-election renewals for the three controller sidecars: 15 s
  # instead of 5 s, lease 60 s. The chart has no setting for this, so a
  # post-renderer adds the flags (files/nfs-csi-lease-postrender.sh, which says
  # why; tests/nfs-csi-lease-postrender.test.sh).
  postrender = {
    binary_path = "${path.module}/files/nfs-csi-lease-postrender.sh"
  }
}

# Legacy name, now being migrated away from (Viktor, 2026-09-01 — this reverses
# the "not worth the churn" call recorded here previously). The backend is the
# Proxmox host NFS (var.nfs_server = 192.168.1.127); TrueNAS was decommissioned
# 2026-04-13, so this name points at a product that no longer exists here. The
# count has grown from 48 bound PVs to 74, which is the argument for doing it
# now rather than later: the cost only rises.
#
# It is NOT renamed in place. storageClassName is immutable on both PV and PVC,
# so a change recreates the pair, and pvc-protection blocks that until no pod
# mounts the claim — a stack has to be scaled to zero for its own migration.
# So nfs-pve is added ALONGSIDE and stacks move over one at a time by passing
# storage_class_name to modules/kubernetes/nfs_volume. This object stays until
# the last PV referencing it is gone. Note that a bound pair does not consult
# the StorageClass object at all, so nothing breaks while both exist.
resource "kubernetes_storage_class" "nfs_truenas" {
  metadata {
    name = "nfs-truenas"
  }
  storage_provisioner = "nfs.csi.k8s.io"
  reclaim_policy      = "Retain"
  volume_binding_mode = "Immediate"

  mount_options = [
    "nfsvers=4.1", # 4.2 server-side COPY hangs on the Proxmox host kernel, see modules/kubernetes/nfs_volume var.nfs_version
    "soft",
    "timeo=30",
    "retrans=3",
    "actimeo=5",
  ]

  parameters = {
    server = var.nfs_server
    share  = "/srv/nfs"
  }
}

# The same Proxmox-host export as nfs-truenas above, under a name that says
# what it actually is. New volumes should use this; existing ones migrate
# per stack. Identical parameters and mount options on purpose — this is a
# renaming, not a behaviour change.
resource "kubernetes_storage_class" "nfs_pve" {
  metadata {
    name = "nfs-pve"
  }
  storage_provisioner = "nfs.csi.k8s.io"
  reclaim_policy      = "Retain"
  volume_binding_mode = "Immediate"

  mount_options = [
    "nfsvers=4.1", # 4.2 server-side COPY hangs on the Proxmox host kernel, see modules/kubernetes/nfs_volume var.nfs_version
    "soft",
    "timeo=30",
    "retrans=3",
    "actimeo=5",
  ]

  parameters = {
    server = var.nfs_server
    share  = "/srv/nfs"
  }
}

# The Synology (192.168.1.13), a different machine entirely. Exactly one volume
# lives here today — navidrome-music on /volume1/music — and until 2026-09-01 it
# was labelled nfs-truenas like everything else, because the module hardcoded
# that name regardless of which server the caller passed. That is how a 5.76 TB
# Synology share came to be reported as a 10Gi PVC "91.1% full" by the health
# check. Its free space is watched by OffsiteDestinationFillingUp / AlmostFull,
# not by PVC thresholds.
resource "kubernetes_storage_class" "nfs_synology" {
  metadata {
    name = "nfs-synology"
  }
  storage_provisioner = "nfs.csi.k8s.io"
  reclaim_policy      = "Retain"
  volume_binding_mode = "Immediate"

  mount_options = [
    "nfsvers=4",
    "soft",
    "timeo=30",
    "retrans=3",
    "actimeo=5",
  ]

  parameters = {
    server = var.synology_nfs_server
    share  = "/volume1"
  }
}

variable "synology_nfs_server" {
  description = "Synology NFS server. Distinct from var.nfs_server (the Proxmox host); only navidrome-music uses it today."
  type        = string
  default     = "192.168.1.13"
}
