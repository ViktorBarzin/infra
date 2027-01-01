# -----------------------------------------------------------------------------
# Restore test of pg-cluster-v18 from the OFF-HOST copy of its WAL archive
# (plan docs/plans/2026-12-26-postgres-wal-archive.md, step 7; runbook
# docs/runbooks/restore-postgresql.md, "Restore test").
#
#   pg-restore-test (Thu)    files/pg-restore-test.sh:
#     init "marker": one row into verify_probe.wal_restore_marker on the live
#       primary, pg_switch_wal(), wait until that segment is archived
#     init "check" (files/pg-backup-check.py), every week, writes nothing:
#       /srv/nfs/cloud-buckets/current/pg-cluster-v18-wal  (garage-backup's copy)
#         └─ newest base before the target reads whole; WAL unbroken to it
#     main, first Thursday of a month only ("full"):
#       the copy └─ rclone serve s3, read-only ──> throwaway Cluster "restore"
#          in namespace pg-restore-test, bootstrap.recovery to a target time
#          └─ marker check, pg_dump terraform_state
#     main, always: Pushgateway group mode=check|full, delete all
#
# Thursday 04:00 UTC: the Wednesday 13:00 base has reached the NFS copy in the
# nightly chain (00:00 to about 03:00), and the night leaves the live database
# quiet. A full restore writes the whole data directory (about 30 GB from a
# 7 GB compressed base) and replays the WAL since Wednesday onto
# proxmox-lvm-encrypted-sas-scratch (encrypted, since the data is personal;
# reclaim Delete, so the volume goes with the Cluster), in about 45 minutes.
# The class is uncapped, and the volume shares sdd with the live CNPG volumes:
# during the restore sdd is ~99% busy and the primary stalls on IO (41-59% on
# 2026-12-30). Capped classes (300 IOPS / 40 MB/s, then 150 / 20) made CNPG's
# recovery poll miss its fixed 5 s connect timeout, so the test never passed.
# So the full restore runs monthly and the read-only check the other weeks
# (Viktor, 2027-01-01): about 30 GB written a month instead of about 130.
# -----------------------------------------------------------------------------

resource "kubernetes_namespace" "pg_restore_test" {
  metadata {
    name = "pg-restore-test"
    labels = merge({
      tier = "4-aux"
    }, var.restore_test_restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# garage-backup's copy of the bucket, mounted read-only by the rclone server.
# Owned by uid 10001 (the backup uid), which the rclone pod runs as.
module "nfs_pg_restore_copy" {
  source             = "../../../../modules/kubernetes/nfs_volume"
  name               = "pg-restore-test-copy"
  namespace          = kubernetes_namespace.pg_restore_test.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/cloud-buckets/current/pg-cluster-v18-wal"
  storage            = "200Gi"
  storage_class_name = "nfs-pve"
}

# The same copy, mounted read-only into the CronJob's "check" init container
# (a PVC serves its own namespace only).
module "nfs_pg_backup_check_copy" {
  source             = "../../../../modules/kubernetes/nfs_volume"
  name               = "pg-backup-check-copy"
  namespace          = kubernetes_namespace.dbaas.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/cloud-buckets/current/pg-cluster-v18-wal"
  storage            = "200Gi"
  storage_class_name = "nfs-pve"
}

# ── Restore test ──

# verify_probe's password (Vault static role pg-verify-probe, rotated on
# Tuesdays) for the marker step; the role owns the verify_probe database and
# may run pg_switch_wal() there (null_resource.pg_verify_probe, main.tf).
resource "kubernetes_manifest" "pg_restore_test_creds" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "pg-restore-test-creds"
      namespace = kubernetes_namespace.dbaas.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { name = "vault-database", kind = "ClusterSecretStore" }
      target          = { name = "pg-restore-test-creds" }
      data = [{
        secretKey = "PGPASSWORD"
        remoteRef = { key = "static-creds/pg-verify-probe", property = "password" }
      }]
    }
  }
}

resource "kubernetes_service_account_v1" "pg_restore_test" {
  metadata {
    name      = "pg-restore-test"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
}

# Reads the source Cluster's image.
resource "kubernetes_role_v1" "pg_restore_test_source" {
  metadata {
    name      = "pg-restore-test-source"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  rule {
    api_groups     = ["postgresql.cnpg.io"]
    resources      = ["clusters"]
    resource_names = ["pg-cluster-v18"]
    verbs          = ["get"]
  }
}

resource "kubernetes_role_binding_v1" "pg_restore_test_source" {
  metadata {
    name      = "pg-restore-test-source"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.pg_restore_test_source.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.pg_restore_test.metadata[0].name
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
}

# Makes and deletes the throwaway objects in the scratch namespace only.
resource "kubernetes_role_v1" "pg_restore_test_scratch" {
  metadata {
    name      = "pg-restore-test"
    namespace = kubernetes_namespace.pg_restore_test.metadata[0].name
  }
  rule {
    api_groups = ["postgresql.cnpg.io"]
    resources  = ["clusters"]
    verbs      = ["get", "list", "watch", "create", "patch", "delete"]
  }
  rule {
    api_groups = ["barmancloud.cnpg.io"]
    resources  = ["objectstores"]
    verbs      = ["get", "list", "create", "patch", "delete"]
  }
  rule {
    api_groups = [""]
    resources  = ["secrets", "services"]
    verbs      = ["get", "list", "create", "patch", "delete"]
  }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "replicasets"]
    verbs      = ["get", "list", "watch", "create", "patch", "delete"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/exec"]
    verbs      = ["create"]
  }
}

resource "kubernetes_role_binding_v1" "pg_restore_test_scratch" {
  metadata {
    name      = "pg-restore-test"
    namespace = kubernetes_namespace.pg_restore_test.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.pg_restore_test_scratch.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.pg_restore_test.metadata[0].name
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
}

resource "kubernetes_config_map" "pg_restore_test" {
  metadata {
    name      = "pg-restore-test"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  data = {
    "pg-restore-test.sh" = file("${path.module}/files/pg-restore-test.sh")
    "pg-backup-check.py" = file("${path.module}/files/pg-backup-check.py")
  }
}

resource "kubernetes_cron_job_v1" "pg_restore_test" {
  metadata {
    name      = "pg-restore-test"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  spec {
    schedule                      = "0 4 * * 4"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 2
    failed_jobs_history_limit     = 2
    job_template {
      metadata {}
      spec {
        # One attempt: a failed run pushes pg_restore_test_success 0
        # (PGRestoreTestFailed) and cleans up; next Thursday tries again.
        # Which mode runs is the script's choice (first Thursday: full).
        backoff_limit = 0
        # 4 h: the script's 3 h READY_TIMEOUT plus the checks and cleanup.
        active_deadline_seconds = 14400
        template {
          metadata {
            labels = { app = "pg-restore-test" }
          }
          spec {
            priority_class_name  = var.restart_group.class
            service_account_name = kubernetes_service_account_v1.pg_restore_test.metadata[0].name
            restart_policy       = "Never"
            # Writes this run's marker on the live primary and waits for its
            # segment in the archive. It always exits 0 and leaves its result
            # in /work; the main container fails the run on a failed step, so
            # one path pushes pg_restore_test_success 0.
            init_container {
              name = "marker"
              # The cluster's own image: psql of the same major, already on the nodes.
              image   = var.pg_cluster_v18_image
              command = ["bash", "/scripts/pg-restore-test.sh", "marker"]
              env {
                name  = "PGHOST"
                value = "pg-cluster-v18-rw.dbaas.svc.cluster.local"
              }
              env {
                name  = "PGUSER"
                value = "verify_probe"
              }
              env {
                name  = "PGCONNECT_TIMEOUT"
                value = "10"
              }
              env {
                name = "PGPASSWORD"
                value_from {
                  secret_key_ref {
                    name = "pg-restore-test-creds"
                    key  = "PGPASSWORD"
                  }
                }
              }
              resources {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { memory = "64Mi" }
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
            }
            # Reads the off-host copy and writes nothing to disk; leaves its
            # result in /work like "marker". The Barman Cloud sidecar image
            # (the one plugin-barman-cloud 0.9.0 in stacks/cnpg injects, so it
            # is on the nodes) is the image here with Python and zstandard.
            init_container {
              name    = "check"
              image   = "ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0@sha256:c669259e20ed1e11fad821f735c396c19d929985aa05b9544b13ecc8b5a386d0"
              command = ["python3", "/scripts/pg-backup-check.py"]
              env {
                name  = "COPY_DIR"
                value = "/copy/pg-cluster-v18"
              }
              env {
                name  = "WORK_DIR"
                value = "/work"
              }
              resources {
                requests = { cpu = "200m", memory = "64Mi" }
                limits   = { memory = "256Mi" }
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
              volume_mount {
                name       = "copy"
                mount_path = "/copy"
                read_only  = true
              }
            }
            container {
              name    = "test"
              image   = "bitnami/kubectl:latest@sha256:c6149e8b08dd684f5f65ddf3049c70ab6395d0c67c04943ad78ecc786c5ba8b3"
              command = ["bash", "/scripts/pg-restore-test.sh"]
              env {
                # The rclone pin stacks/garage uses for the backup it reads.
                name  = "RCLONE_IMAGE"
                value = "docker.io/rclone/rclone:1.76.0@sha256:7cbeec24a44f206067597c0368be4de90ae19a64d5113c7d1938bd737a81e466"
              }
              env {
                name  = "COPY_PVC"
                value = module.nfs_pg_restore_copy.claim_name
              }
              env {
                name  = "NS"
                value = kubernetes_namespace.pg_restore_test.metadata[0].name
              }
              resources {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { memory = "128Mi" }
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
            }
            volume {
              name = "work"
              empty_dir {}
            }
            volume {
              name = "copy"
              persistent_volume_claim {
                claim_name = module.nfs_pg_backup_check_copy.claim_name
                read_only  = true
              }
            }
            volume {
              name = "scripts"
              config_map {
                name = kubernetes_config_map.pg_restore_test.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
  depends_on = [kubernetes_manifest.pg_restore_test_creds]
}
