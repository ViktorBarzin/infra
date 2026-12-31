resource "kubernetes_namespace" "proxmox_csi" {
  metadata {
    name = "proxmox-csi"
    labels = merge({
      tier                               = var.tier
      "resource-governance/custom-quota" = "true"
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

locals {
  # The chart pin. It is a local, not a literal in helm_release, because
  # local.node_plugin_image below reads it. Renovate's terraform manager reads
  # only a literal helm_release version, so this line carries the annotation
  # for custom manager shape B (renovate.json5) instead, with the same dep the
  # terraform manager reported before: branch, commit and Renovate-Dep trailer
  # stay the same.
  # renovate: datasource=docker depName=proxmox-csi-plugin packageName=ghcr.io/sergelogvinov/charts/proxmox-csi-plugin
  chart_version = "0.5.17"

  # infra#332: the node plugin in app v0.23.0 runs fstrim on a staging path
  # that is no longer a mount after a node reboot, trims the root disk under
  # its single volume lock, and blocks every mount on that node. The upstream
  # fix (sergelogvinov/proxmox-csi-plugin#729, commit fc1cd5b) is merged but
  # not released. Viktor approved on 2026-12-26 running the upstream `edge`
  # build of the NODE plugin only, pinned by digest (main at 2fdba88, built
  # 2026-12-25).
  #
  # The CONTROLLER runs the edge build of the same commit too, since
  # 2026-12-29 (Viktor: freed-space handback for the encrypted SAS volumes).
  # v0.23.0's ControllerPublishVolume builds the disk only from the PV's
  # volume attributes, which are immutable, so a VolumeAttributesClass set
  # later is lost at the next attach. Upstream 8c7bbbb (in main at 2fdba88)
  # merges the class's parameters on every publish; the `proxmox-discard`
  # class below depends on it.
  #
  # The override applies only while the chart is one that ships app v0.23.0
  # (0.5.17 to 0.5.19; Renovate already offers 0.5.19). The first chart for
  # v0.23.1 is not in this list, so Renovate's bump of chart_version drops the
  # override in the same commit and the chart's own node image takes over.
  # Do not add a chart version here unless its appVersion is still v0.23.0.
  node_edge_chart_versions = ["0.5.17", "0.5.18", "0.5.19"]
  node_plugin_image = contains(local.node_edge_chart_versions, local.chart_version) ? {
    image = { tag = "edge@sha256:60eb0061249463f2b7516a6f685d456450ede3e3ba67903b619e0b42dd06313e" }
  } : {}
  controller_plugin_image = contains(local.node_edge_chart_versions, local.chart_version) ? {
    image = { tag = "edge@sha256:106227b58481068421bf5b538dd1fee12482f5ba66afd8953b69bb91c0a68f96" }
  } : {}
}

resource "helm_release" "proxmox_csi" {
  namespace        = kubernetes_namespace.proxmox_csi.metadata[0].name
  create_namespace = false
  name             = "proxmox-csi-plugin"
  atomic           = true
  cleanup_on_fail  = true
  timeout          = 300

  repository = "oci://ghcr.io/sergelogvinov/charts"
  chart      = "proxmox-csi-plugin"
  version    = local.chart_version

  depends_on = [kubernetes_manifest.external_secret_config]

  values = [yamlencode({
    # Two controller pods, so a node going down does not stop volume attaches.
    # The chart reads the top-level replicaCount; the controller.replicas key
    # set here until 2026-10-24 was ignored, so the controller always ran as
    # one pod. On 2026-10-23 that pod was evicted with its node and attaches
    # stalled until 07:27. The sidecars elect a leader, and the chart's
    # hostname spread (DoNotSchedule) puts the two pods on different nodes.
    replicaCount = 2

    # The cluster config (API URL and token) is the Secret that the
    # proxmox-csi-config ExternalSecret renders below (ADR-0046).
    existingConfigSecret = "proxmox-csi-config"

    # StorageClass for block volumes on existing HDD thin pool.
    # `resize.topolvm.io/enabled=true` opts the SC into pvc-autoresizer:
    # without it, the controller filters this SC out and never patches its
    # PVCs no matter how full they get. Required alongside the per-PVC
    # threshold/increase/storage_limit annotations.
    #
    # Every thin-pool class has discard: qemu discard=on passes the guest's
    # TRIM to LVM and the ext4 `discard` mount option sends it as files are
    # deleted. Without it a thin LV keeps every block it ever wrote (sas/data
    # reached 88% on 2026-12-29 with filesystems holding 230 GB of it).
    # StorageClass parameters are immutable, so changing one here means
    # `kubectl delete storageclass <name>` right before the apply; existing
    # PVs keep working. Encrypted volumes also need the LUKS2 allow-discards
    # flag, which proxmox-csi does not set: docs/runbooks/proxmox-csi-discard.md.
    storageClass = [
      {
        name                 = "proxmox-lvm"
        storage              = "local-lvm"
        reclaimPolicy        = "Retain"
        fstype               = "ext4"
        ssd                  = false
        cache                = "none"
        volumeBindingMode    = "WaitForFirstConsumer"
        allowVolumeExpansion = true
        annotations = {
          "resize.topolvm.io/enabled" = "true"
        }
        extraParameters = {
          discard = "on"
        }
        mountOptions = ["discard"]
      },
      {
        name                 = "proxmox-lvm-encrypted"
        storage              = "local-lvm"
        reclaimPolicy        = "Retain"
        fstype               = "ext4"
        ssd                  = false
        cache                = "none"
        volumeBindingMode    = "WaitForFirstConsumer"
        allowVolumeExpansion = true
        annotations = {
          "resize.topolvm.io/enabled" = "true"
        }
        extraParameters = {
          discard                                           = "on"
          "csi.storage.k8s.io/node-stage-secret-name"       = "proxmox-csi-encryption"
          "csi.storage.k8s.io/node-stage-secret-namespace"  = "kube-system"
          "csi.storage.k8s.io/node-expand-secret-name"      = "proxmox-csi-encryption"
          "csi.storage.k8s.io/node-expand-secret-namespace" = "kube-system"
        }
        mountOptions = ["discard"]
      },
      # The same two classes on the 600GB 10K SAS RAID1 (PERC VD, VG `sas`,
      # Proxmox storage `sas-lvm`), added 2026-11-03 to take random-I/O load
      # off sdc. Created empty: which workloads move here is decided
      # separately (docs/architecture/storage.md). 558 GB usable, so this
      # pair is for small, hot volumes, never bulk data.
      # The Samsung 850 EVO SSD (sdb, VG ssd, Proxmox storage `ssd`, thick
      # LVM), added 2026-11-03. One consumer drive, no mirror, no power-loss
      # protection, and outside lvm-pvc-snapshot/daily-backup (those walk thin
      # pools only), so it is for READ-heavy, REGENERABLE caches only: never a
      # database, never user data. Thick LVM allocates the full size up front.
      {
        name                 = "proxmox-lvm-ssd"
        storage              = "ssd"
        reclaimPolicy        = "Retain"
        fstype               = "ext4"
        ssd                  = true
        cache                = "none"
        volumeBindingMode    = "WaitForFirstConsumer"
        allowVolumeExpansion = true
        annotations = {
          "resize.topolvm.io/enabled" = "true"
        }
      },
      # Regenerable caches on the SAS pool (buildkitd, Renovate). Unencrypted,
      # so freed blocks can reach the thin pool: qemu discard=on passes the
      # guest's TRIM to LVM, and the ext4 discard mount option sends it as
      # files are deleted. Without discard, a thin LV keeps every block it
      # ever wrote: buildkitd's GC holds 40 GB of files, yet its LV on the
      # old Retain class `proxmox-lvm-sas` (no discard) reached 55.6 GB and
      # took sas/data to 88% on 2026-12-29. Delete, because a cache is safe
      # to lose and a Retain class leaves its LV behind.
      {
        name                 = "proxmox-lvm-sas-cache"
        storage              = "sas-lvm"
        reclaimPolicy        = "Delete"
        fstype               = "ext4"
        ssd                  = false
        cache                = "none"
        volumeBindingMode    = "WaitForFirstConsumer"
        allowVolumeExpansion = true
        annotations = {
          "resize.topolvm.io/enabled" = "true"
        }
        extraParameters = {
          discard = "on"
        }
        mountOptions = ["discard"]
      },
      {
        name                 = "proxmox-lvm-encrypted-sas"
        storage              = "sas-lvm"
        reclaimPolicy        = "Retain"
        fstype               = "ext4"
        ssd                  = false
        cache                = "none"
        volumeBindingMode    = "WaitForFirstConsumer"
        allowVolumeExpansion = true
        annotations = {
          "resize.topolvm.io/enabled" = "true"
        }
        extraParameters = {
          discard                                           = "on"
          "csi.storage.k8s.io/node-stage-secret-name"       = "proxmox-csi-encryption"
          "csi.storage.k8s.io/node-stage-secret-namespace"  = "kube-system"
          "csi.storage.k8s.io/node-expand-secret-name"      = "proxmox-csi-encryption"
          "csi.storage.k8s.io/node-expand-secret-namespace" = "kube-system"
        }
        mountOptions = ["discard"]
      },
      # Throwaway volumes on the SAS pool: the Immich restore test's scratch
      # volume. The other classes are Retain, so deleting the PVC kept the
      # LV: the first restore runs on 2026-12-27 left 4 Released PVs (80Gi +
      # 3x 10Gi) holding sas/data space, which took the pool past 85% used
      # (SASThinPoolFilling) and under lvm-pvc-snapshot's 10% floor, so the
      # SAS PVCs got no snapshot that night. Delete frees the LV with the
      # PVC. Only for data that is safe to lose the moment its pod ends.
      {
        name                 = "proxmox-lvm-encrypted-sas-scratch"
        storage              = "sas-lvm"
        reclaimPolicy        = "Delete"
        fstype               = "ext4"
        ssd                  = false
        cache                = "none"
        volumeBindingMode    = "WaitForFirstConsumer"
        allowVolumeExpansion = true
        extraParameters = {
          discard                                           = "on"
          "csi.storage.k8s.io/node-stage-secret-name"       = "proxmox-csi-encryption"
          "csi.storage.k8s.io/node-stage-secret-namespace"  = "kube-system"
          "csi.storage.k8s.io/node-expand-secret-name"      = "proxmox-csi-encryption"
          "csi.storage.k8s.io/node-expand-secret-namespace" = "kube-system"
        }
        mountOptions = ["discard"]
      },
      # The scratch class capped at 150 IOPS (the plugin sets iops_rd and
      # iops_wr each, so at most ~300 combined) and 20 MB/s, for dbaas
      # pg-restore-test's throwaway CNPG Cluster, which shares sdd with the
      # live CNPG volumes. Uncapped, the manual restore on 2026-12-30 had its
      # volume doing ~950 writes/s + 260 reads/s, all of sdd (99% busy), and
      # the primary pg-cluster-v18-2 stalled on IO 41-59% of the time. The
      # first cap, 300 IOPS / 40 MB/s (class -scratch-capped), was not enough:
      # on the 2026-12-31 weekly run the volume held 40 MB/s (550-750 host
      # writes/s) and, mixed with the primary's 150-370 random cache-miss
      # reads/s, kept sdd 89-94% busy for the whole run (HDDSaturated) with
      # the primary stalled 23-25% (ContainerMemoryThrashing on dbaas/
      # postgres). At 13-29 MB/s earlier in that run, with the primary quiet,
      # sdd was 8-16% busy, so the writes are cheap until they compete with
      # the primary's seeks. Half the cap halves the restore's share; a run
      # takes up to ~2 h per attempt, inside the script's 5 h READY_TIMEOUT.
      # Renamed, not edited, because StorageClass parameters are immutable:
      # Helm can add a class but not change one.
      {
        name                 = "proxmox-lvm-encrypted-sas-scratch-slow"
        storage              = "sas-lvm"
        reclaimPolicy        = "Delete"
        fstype               = "ext4"
        ssd                  = false
        cache                = "none"
        volumeBindingMode    = "WaitForFirstConsumer"
        allowVolumeExpansion = true
        extraParameters = {
          diskIOPS                                          = "150"
          diskMBps                                          = "20"
          discard                                           = "on"
          "csi.storage.k8s.io/node-stage-secret-name"       = "proxmox-csi-encryption"
          "csi.storage.k8s.io/node-stage-secret-namespace"  = "kube-system"
          "csi.storage.k8s.io/node-expand-secret-name"      = "proxmox-csi-encryption"
          "csi.storage.k8s.io/node-expand-secret-namespace" = "kube-system"
        }
        mountOptions = ["discard"]
      },
    ]

    # Sidecar leader election: lease 120s, renew deadline 90s, retry 30s.
    # The sidecar defaults (15s/10s/5s) give up on the lease after one slow
    # etcd write, because etcd's WAL shares the pve HDD sdc with every VM
    # disk. Each sidecar then exits, so all three restarted ~38 times in the
    # 3 days to 2026-10-19, mostly in the same seconds as the other
    # controllers; 60s/45s/15s from then. 120s/90s/30s since 2026-12-27
    # (Viktor, etcd write cut): the three leases write 0.1/s instead of 0.2/s.
    # client-go requires lease > renew deadline > 1.2 x retry: 120 > 90 > 36.
    # COST: when the leader pod dies without releasing its lease, the other
    # replica takes over after up to 120s (was 60s); until then no Proxmox
    # volume is provisioned, attached or resized, so a pod that needs a new
    # attach waits that long. The chart replaces its default args with these
    # lists, so --default-fstype=ext4 is repeated for the attacher and
    # provisioner.
    controller = {
      plugin = local.controller_plugin_image
      resources = {
        requests = { cpu = "10m", memory = "32Mi" }
        limits   = { memory = "64Mi" }
      }
      attacher = {
        args = concat(["--default-fstype=ext4"], local.sidecar_leader_election_args)
      }
      provisioner = {
        args = concat(["--default-fstype=ext4"], local.sidecar_leader_election_args)
      }
      resizer = {
        args = local.sidecar_leader_election_args
      }
    }

    # LUKS2 Argon2id key derivation needs ~1GiB memory (memory id=712).
    # Request bumped from 64Mi → 1024Mi (2026-05-23) so the pod is reserved
    # for the unlock burst instead of risking OOM under node pressure.
    node = {
      # reboot-self-heal Phase 2: node.tolerations REPLACES the chart's default
      # list, so the 3 defaults (karpenter/unschedulable/disk-pressure) are
      # re-listed here alongside the GPU toleration. Without nvidia.com/gpu the
      # CSI node plugin is evicted from the GPU-tainted k8s-node1 (breaks volume
      # attach on node1 — CRITICAL).
      tolerations = [
        { key = "karpenter.sh/disrupted", operator = "Exists", effect = "NoSchedule" },
        { key = "node.kubernetes.io/unschedulable", operator = "Exists", effect = "NoSchedule" },
        { key = "node.kubernetes.io/disk-pressure", operator = "Exists", effect = "NoSchedule" },
        { key = "nvidia.com/gpu", operator = "Exists", effect = "NoSchedule" },
      ]
      plugin = merge({
        resources = {
          requests = { cpu = "10m", memory = "1024Mi" }
          limits   = { memory = "1280Mi" }
        }
      }, local.node_plugin_image)
    }
  })]
}

# Topology labels on K8s nodes — required for Proxmox CSI to map nodes to Proxmox VMs.
# region = Proxmox cluster name, zone = Proxmox node name (where the VM runs).
# All our VMs run on the single Proxmox node "pve".
locals {
  sidecar_leader_election_args = [
    "--leader-election-lease-duration=120s",
    "--leader-election-renew-deadline=90s",
    "--leader-election-retry-period=30s",
  ]

  max_volume_attachments = "20"

  # A node listed here must exist: the labels below and the ghost-reconcile
  # NODES map, which 500'd on a missing 206.conf after the first k8s-node6 was
  # destroyed 2026-07-18, both read it.
  k8s_nodes = {
    "k8s-master" = { vmid = 200, proxmox_node = "pve" }
    "k8s-node1"  = { vmid = 201, proxmox_node = "pve" }
    "k8s-node2"  = { vmid = 202, proxmox_node = "pve" }
    "k8s-node3"  = { vmid = 203, proxmox_node = "pve" }
    "k8s-node4"  = { vmid = 204, proxmox_node = "pve" }
    "k8s-node5"  = { vmid = 205, proxmox_node = "pve" }
  }
}

resource "null_resource" "node_labels" {
  for_each = local.k8s_nodes

  # max-volume-attachments: 20 since 2026-11-09 (was 28). The scheduler's
  # NodeVolumeLimits filter enforces it through CSINode.allocatable.count, so no
  # node VM is ever asked to carry more than 20 hotplugged PVC disks. Hotplug
  # failures (query-pci timeouts, ghosts, half-attaches) have happened at 20-23
  # disks per VM; 28 let a node pack into that zone (k8s-node4 reached 27 on
  # 2026-11-09). The plugin's own ceiling is 29 (pkg/csi/utils.go:662 at v0.22.0)
  # and its default without this label is 24. Cluster headroom is watched by the
  # BlockVolumeHeadroomLow alert, not per node. Why not spread or rebalance by
  # volume count: docs/plans/2026-11-09-volume-aware-scheduling-design.md.
  provisioner "local-exec" {
    command = <<-EOT
      kubectl --kubeconfig=${var.kube_config_path} label node ${each.key} \
        topology.kubernetes.io/region=${var.proxmox_cluster_name} \
        topology.kubernetes.io/zone=${each.value.proxmox_node} \
        node.csi.proxmox.sinextra.dev/name=${each.key} \
        csi.proxmox.sinextra.dev/max-volume-attachments=${local.max_volume_attachments} \
        --overwrite
    EOT
  }

  triggers = {
    region      = var.proxmox_cluster_name
    zone        = each.value.proxmox_node
    max_volumes = local.max_volume_attachments
  }
}

# The node plugin reads the label only in NodeGetInfo, at registration, and the
# CSIDriver sets no nodeAllocatableUpdatePeriodSeconds, so CSINode keeps the old
# count until the plugin re-registers. Restart the node DaemonSet when the cap
# changes. Existing mounts and LUKS mappings survive a node-plugin restart.
resource "null_resource" "node_plugin_reregister" {
  depends_on = [null_resource.node_labels]

  provisioner "local-exec" {
    command = <<-EOT
      kubectl --kubeconfig=${var.kube_config_path} -n proxmox-csi rollout restart daemonset/proxmox-csi-plugin-node && \
      kubectl --kubeconfig=${var.kube_config_path} -n proxmox-csi rollout status daemonset/proxmox-csi-plugin-node --timeout=600s
    EOT
  }

  triggers = {
    max_volumes = local.max_volume_attachments
  }
}

# --- RBAC for PVE host snapshot restore script ---
# Provides kubectl access from the Proxmox host for the lvm-pvc-snapshot restore subcommand.
# Minimal permissions: read PVs/PVCs/Pods, scale Deployments/StatefulSets.

resource "kubernetes_service_account" "pve_snapshot_admin" {
  metadata {
    name      = "pve-snapshot-admin"
    namespace = "kube-system"
  }
}

resource "kubernetes_secret" "pve_snapshot_admin_token" {
  metadata {
    name      = "pve-snapshot-admin-token"
    namespace = "kube-system"
    annotations = {
      "kubernetes.io/service-account.name" = kubernetes_service_account.pve_snapshot_admin.metadata[0].name
    }
  }
  type = "kubernetes.io/service-account-token"
}

resource "kubernetes_cluster_role" "pve_snapshot_admin" {
  metadata {
    name = "pve-snapshot-admin"
  }

  rule {
    api_groups = [""]
    resources  = ["persistentvolumes", "persistentvolumeclaims", "pods"]
    verbs      = ["get", "list"]
  }

  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "statefulsets", "replicasets"]
    verbs      = ["get", "list", "update", "patch"]
  }

  rule {
    api_groups = ["apps"]
    resources  = ["deployments/scale", "statefulsets/scale"]
    verbs      = ["get", "update", "patch"]
  }

  # nightly-chain on the host (scripts/nightly-chain.sh, since 2026-11-10)
  # starts the night's backup Jobs from their suspended CronJobs
  # (`kubectl create job --from=cronjob/...`) and waits for them.
  rule {
    api_groups = ["batch"]
    resources  = ["cronjobs"]
    verbs      = ["get", "list"]
  }

  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["get", "list", "create"]
  }

  # ...and holds kured's node lock (the weave.works/kured-node-lock
  # annotation on the kured DaemonSet, scripts/kured-lock.sh) for the night,
  # so no reboot or upgrade drain overlaps the backups. Only that DaemonSet.
  rule {
    api_groups     = ["apps"]
    resources      = ["daemonsets"]
    resource_names = ["kured"]
    verbs          = ["get", "patch"]
  }
}

resource "kubernetes_cluster_role_binding" "pve_snapshot_admin" {
  metadata {
    name = "pve-snapshot-admin"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.pve_snapshot_admin.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.pve_snapshot_admin.metadata[0].name
    namespace = "kube-system"
  }
}

# The boot watchdog (specs/008-host-boot) reads the cluster through the
# host's /root/.kube/config, which is this service account, via its wrapper
# playbooks/files/pve/boot-watchdog-pve: node readiness and the Cold-start
# controller's hold on namespaces (spec 014). Read only. No pod logs: its
# issues are public.
resource "kubernetes_cluster_role" "pve_boot_watchdog" {
  metadata {
    name = "pve-boot-watchdog"
  }

  rule {
    api_groups = [""]
    resources  = ["nodes", "namespaces"]
    verbs      = ["get", "list"]
  }
}

resource "kubernetes_cluster_role_binding" "pve_boot_watchdog" {
  metadata {
    name = "pve-boot-watchdog"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.pve_boot_watchdog.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.pve_snapshot_admin.metadata[0].name
    namespace = "kube-system"
  }
}

# --- ExternalSecret for the plugin's cluster config (ADR-0046) ---
# The controller reads /etc/proxmox/config.yaml. ESO renders it from Vault
# secret/viktor, so the API token stays out of the Helm values and the state.
# The template matches the chart's own toYaml rendering byte for byte, which
# has no trailing newline, hence chomp().
resource "kubernetes_manifest" "external_secret_config" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "proxmox-csi-config"
      namespace = kubernetes_namespace.proxmox_csi.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "ClusterSecretStore"
        name = "vault-kv"
      }
      target = {
        name           = "proxmox-csi-config"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          data = {
            "config.yaml" = chomp(<<-EOT
              clusters:
              - insecure: true
                region: ${var.proxmox_cluster_name}
                token_id: {{ .token_id }}
                token_secret: {{ .token_secret }}
                url: ${var.proxmox_url}
              features:
                provider: default
            EOT
            )
          }
        }
      }
      data = [
        { secretKey = "token_id", remoteRef = { key = "viktor", property = "proxmox_csi_token_id" } },
        { secretKey = "token_secret", remoteRef = { key = "viktor", property = "proxmox_csi_token_secret" } },
      ]
    }
  }
}

# --- ExternalSecret for LUKS encryption passphrase ---
# Creates K8s Secret "proxmox-csi-encryption" in kube-system from Vault KV.
# Referenced by the proxmox-lvm-encrypted StorageClass for node-stage and node-expand.
resource "kubernetes_manifest" "external_secret_encryption" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "proxmox-csi-encryption"
      namespace = "kube-system"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "ClusterSecretStore"
        name = "vault-kv"
      }
      target = {
        name           = "proxmox-csi-encryption"
        creationPolicy = "Owner"
        deletionPolicy = "Retain"
      }
      data = [{
        secretKey = "encryption-passphrase"
        remoteRef = {
          key      = "viktor"
          property = "proxmox_csi_encryption_passphrase"
        }
      }]
    }
  }
}

# TRIM pass-through for volumes made before their class had discard: set
# spec.volumeAttributesClassName = "proxmox-discard" on the PVC. The
# controller applies it to the attached disk as a Proxmox pending change and,
# with the edge build above, at every later attach. An encrypted volume also
# needs the allow-discards flag in its LUKS2 header, because proxmox-csi opens
# LUKS without --allow-discards: docs/runbooks/proxmox-csi-discard.md.
resource "kubernetes_manifest" "vac_discard" {
  manifest = {
    apiVersion = "storage.k8s.io/v1"
    kind       = "VolumeAttributesClass"
    metadata   = { name = "proxmox-discard" }
    driverName = "csi.proxmox.sinextra.dev"
    parameters = { discard = "on" }
  }
}
