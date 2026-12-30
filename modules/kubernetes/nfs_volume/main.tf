variable "name" {
  description = "Unique name for PV and PVC (convention: <service>-<purpose>)"
  type        = string
}

variable "namespace" {
  description = "Kubernetes namespace for the PVC"
  type        = string
}

variable "nfs_server" {
  description = "NFS server address"
  type        = string
}

variable "nfs_path" {
  description = "NFS export path (e.g. /mnt/main/myservice)"
  type        = string
}

variable "storage_class_name" {
  description = <<-EOT
    Binding label for the PV/PVC pair. NOT a provisioner: every volume this
    module makes is STATIC, so the class name is only the string Kubernetes
    matches a claim to a volume by, and the StorageClass object is not even
    consulted once a pair is bound.

    Default nfs-pve, the Proxmox host export (since 2026-12-30). Pass
    "nfs-synology" for a volume on the Synology. Until 2026-12-29 the
    default was nfs-truenas, a name left from TrueNAS (decommissioned
    2026-04-13); every volume moved off it one stack at a time and the class
    was then deleted.

    Changing a bound volume's class recreates the claim, not the data:
    storageClassName is immutable on the PVC only, and the PV updates in
    place, keeping its csi volumeAttributes.share. Two things stall that
    apply if unhandled:

      - The pvc-protection finalizer holds the PVC Terminating for as long as
        ANY pod mounts it, finished CronJob pods included, so the mounting
        workload has to be scaled to zero. The next apply restores its
        replicas from HCL.
      - Deleting the PVC leaves the PV Released with a stale spec.claimRef, and
        this module pins volume_name on the PVC (below), so the replacement
        claim binds to nothing and terraform waits on wait_until_bound. Clear
        it the moment the PV goes Released:
          kubectl patch pv <name> --type=merge -p '{"spec":{"claimRef":null}}'
        which takes the PV Released -> Available.
  EOT
  type        = string
  default     = "nfs-pve"
}

variable "storage" {
  description = "Storage capacity (informational for NFS)"
  type        = string
  default     = "10Gi"
}

variable "nfs_version" {
  description = <<-EOT
    Value for the nfsvers= mount option. Default 4.1 (since 2026-11-03).

    NFS 4.2 adds server-side COPY, and since the Proxmox host booted kernel
    7.0.14-25 on 2026-10-23 every copy_file_range over 4.2 writes all the bytes
    and then never returns: the client waits in handle_async_copy for a
    completion callback that does not arrive. Node's fs.copyFile and coreutils
    cp both use copy_file_range. 4.1 has no COPY operation, so the client reads
    and writes the data itself (3 MB in 67 ms, measured 2026-11-02).

    What 4.1 gives up: user extended attributes (setxattr returns EOPNOTSUPP;
    4.2 supports them) and native fallocate (glibc's posix_fallocate falls back
    to writing zeros, verified). Pass "4" to negotiate 4.2 again, e.g. for a
    server without this bug or once the host kernel is fixed.
    Post-mortem: docs/post-mortems/2026-11-02-immich-thumbnails-nfs-copy-hang.md.
  EOT
  type        = string
  default     = "4.1"
}

variable "access_modes" {
  description = "PV/PVC access modes"
  type        = list(string)
  default     = ["ReadWriteMany"]
}

resource "kubernetes_persistent_volume" "this" {
  metadata {
    name = var.name
  }
  spec {
    capacity = {
      storage = var.storage
    }
    access_modes                     = var.access_modes
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = var.storage_class_name
    volume_mode                      = "Filesystem"

    mount_options = [
      "nfsvers=${var.nfs_version}",
      "soft",
      "timeo=30",
      "retrans=3",
      "actimeo=5",
    ]

    persistent_volume_source {
      csi {
        driver        = "nfs.csi.k8s.io"
        volume_handle = var.name
        volume_attributes = {
          server = var.nfs_server
          share  = var.nfs_path
        }
      }
    }
  }
}

resource "kubernetes_persistent_volume_claim" "this" {
  metadata {
    name      = var.name
    namespace = var.namespace
  }
  spec {
    access_modes       = var.access_modes
    storage_class_name = var.storage_class_name
    volume_name        = kubernetes_persistent_volume.this.metadata[0].name

    resources {
      requests = {
        storage = var.storage
      }
    }
  }
}

output "claim_name" {
  description = "PVC name to use in pod spec persistent_volume_claim blocks"
  value       = kubernetes_persistent_volume_claim.this.metadata[0].name
}
