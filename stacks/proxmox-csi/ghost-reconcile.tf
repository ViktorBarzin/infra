# Ghost-disk auto-reconcile (beads code-dfjn — the prevention half).
#
# proxmox-csi hot-plugs each PVC as a virtio-scsi disk via the Proxmox API.
# A failed detach (query-pci QMP timeout on a disk-heavy VM) leaves a "ghost":
# a scsiN entry in the VM config with NO matching k8s VolumeAttachment. Ghosts
# are invisible to the NodeVolumeLimits scheduler (it counts VAs, not real scsi
# disks), so the node gets oversubscribed until query-pci wedges — the doom loop.
#
# This CronJob closes the loop: every 6 hours it compares each worker VM's real
# scsi disks (Proxmox API) against k8s VolumeAttachments, and safely detaches any
# ghost (`PUT .../config delete=scsiN` — frees the LUN slot, retains the LV, same
# as `qm set --delete scsiN`). Detection mirrors cluster-health check #47.
#
# SAFETY: only acts on `vm-9999-pvc-*` scsi entries with NO VolumeAttachment for
# that PV on that node; re-confirms after a 60s sleep (so an in-flight attach is
# never caught); caps detaches per run. Uses the scoped CSI API token (VM.Config.Disk),
# NOT root SSH. Detach is non-destructive to data (the LV is retained).
#
# Every 6 hours since 2026-12-27 (was 30 min, before that 15; Viktor's etcd
# write cut, docs/plans/2026-12-27-iops-ci-programme.md): each run is a pod,
# about 40 etcd writes on k8s-master. COST: it detached a ghost on 4 of the 14
# days to 2026-12-27, and a ghost now lives up to 6 hours instead of 30 min.
# That matters on a node at its 20-attachment cap (k8s-node5 was at 20 that
# day), where the ghost is a 21st disk the scheduler cannot see.
# Cluster-health check #47 finds a ghost on demand, and a manual Job from this
# CronJob removes it.
#
# LEFTOVER VOLUMES (2026-12-29, Viktor: "Yes, alert on leftovers"; report
# only, nothing deletes). Every Proxmox CSI StorageClass but the scratch one
# keeps a deleted PV's volume (reclaimPolicy Retain, on purpose), and
# /usr/local/bin/lvm-pvc-snapshot on the host keeps snapshotting it every day.
# The same run lists the vm-9999-pvc-* volumes on every Proxmox storage that
# holds images (local-lvm = VG pve, sas-lvm = VG sas, ssd), leaves out the
# _snap_ and _pre- snapshots, and pushes the ones no PV names to Pushgateway
# job csi-leftover-volumes; CsiLeftoverVolume (info) fires after 7 days.
# Needs PV list here and Datastore.Audit for the token (the CSI token has it).
# The script is files/ghost_reconcile.py, tests beside it.

locals {
  # The proxmox-csi namespace; the module labels it from the same entry.
  rg                 = local.restart_groups.critical
  ghost_reconcile_ns = "proxmox-csi"
}

# The PVE API token, copied from Vault by ESO (ADR-0046). The ExternalSecret
# adopted the Secret that the stack wrote until 2026-12-07.
removed {
  from = kubernetes_secret.ghost_reconcile_pve
  lifecycle {
    destroy = false
  }
}

resource "kubernetes_manifest" "ghost_reconcile_pve" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "csi-ghost-reconcile-pve"
      namespace = local.ghost_reconcile_ns
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { kind = "ClusterSecretStore", name = "vault-kv" }
      target = {
        name           = "csi-ghost-reconcile-pve"
        creationPolicy = "Owner"
        template       = { type = "Opaque" }
      }
      data = [
        { secretKey = "token_id", remoteRef = { key = "viktor", property = "proxmox_csi_token_id" } },
        { secretKey = "token_secret", remoteRef = { key = "viktor", property = "proxmox_csi_token_secret" } },
      ]
    }
  }
  depends_on = [module.proxmox-csi]
}

resource "kubernetes_service_account" "ghost_reconcile" {
  metadata {
    name      = "csi-ghost-reconcile"
    namespace = local.ghost_reconcile_ns
  }
  depends_on = [module.proxmox-csi]
}

resource "kubernetes_cluster_role" "ghost_reconcile" {
  metadata { name = "csi-ghost-reconcile" }
  rule {
    api_groups = ["storage.k8s.io"]
    resources  = ["volumeattachments"]
    verbs      = ["get", "list"]
  }
  # The leftover-volume pass compares PV volumeHandles with Proxmox volumes.
  rule {
    api_groups = [""]
    resources  = ["persistentvolumes"]
    verbs      = ["list"]
  }
}

resource "kubernetes_cluster_role_binding" "ghost_reconcile" {
  metadata { name = "csi-ghost-reconcile" }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.ghost_reconcile.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.ghost_reconcile.metadata[0].name
    namespace = local.ghost_reconcile_ns
  }
}

resource "kubernetes_config_map" "ghost_reconcile_script" {
  metadata {
    name      = "csi-ghost-reconcile-script"
    namespace = local.ghost_reconcile_ns
  }
  data = {
    "reconcile.py" = file("${path.module}/files/ghost_reconcile.py")
  }
  depends_on = [module.proxmox-csi]
}

resource "kubernetes_cron_job_v1" "ghost_reconcile" {
  metadata {
    name      = "csi-ghost-reconcile"
    namespace = local.ghost_reconcile_ns
  }
  spec {
    schedule                      = "17 */6 * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        active_deadline_seconds    = 300
        ttl_seconds_after_finished = 600
        template {
          metadata {}
          spec {
            priority_class_name  = local.rg.class
            service_account_name = kubernetes_service_account.ghost_reconcile.metadata[0].name
            restart_policy       = "Never"
            container {
              name              = "reconcile"
              image             = "python:3.15-alpine"
              image_pull_policy = "IfNotPresent"
              command           = ["python3", "/script/reconcile.py"]
              env {
                name  = "PVE_URL"
                value = "https://192.168.1.127:8006/api2/json"
              }
              env {
                name  = "DRY_RUN"
                value = "false"
              }
              env {
                name  = "MAX_DETACH"
                value = "5"
              }
              env {
                name  = "PUSHGATEWAY"
                value = "http://prometheus-prometheus-pushgateway.monitoring.svc.cluster.local:9091"
              }
              env {
                name = "PVE_TOKEN_ID"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.ghost_reconcile_pve.manifest.spec.target.name
                    key  = "token_id"
                  }
                }
              }
              env {
                name = "PVE_TOKEN_SECRET"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.ghost_reconcile_pve.manifest.spec.target.name
                    key  = "token_secret"
                  }
                }
              }
              volume_mount {
                name       = "script"
                mount_path = "/script"
              }
              resources {
                requests = { cpu = "10m", memory = "64Mi" }
                limits   = { memory = "128Mi" }
              }
            }
            volume {
              name = "script"
              config_map {
                name         = kubernetes_config_map.ghost_reconcile_script.metadata[0].name
                default_mode = "0555"
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config] # KYVERNO_LIFECYCLE_V1
  }
  depends_on = [module.proxmox-csi]
}
