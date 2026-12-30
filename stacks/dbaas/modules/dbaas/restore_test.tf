# -----------------------------------------------------------------------------
# Weekly restore test of pg-cluster-v18 from the OFF-HOST copy of its WAL
# archive (plan docs/plans/2026-12-26-postgres-wal-archive.md, step 7; runbook
# docs/runbooks/restore-postgresql.md, "Restore test").
#
#   pg-wal-marker (hourly)   one row with the time into verify_probe.wal_restore_marker
#   pg-restore-test (Thu)    files/pg-restore-test.sh:
#     /srv/nfs/cloud-buckets/current/pg-cluster-v18-wal  (garage-backup's copy)
#       └─ rclone serve s3, read-only ──> throwaway Cluster "restore" in
#          namespace pg-restore-test, bootstrap.recovery to a target time
#          └─ marker check, pg_dump terraform_state, Pushgateway, delete all
#
# Thursday 10:00 UTC: the Wednesday 13:00 base has reached the NFS copy in the
# nightly chain, and the nightly chain (00:00-03:00) is long over. The
# throwaway Cluster restores about 45 GB onto proxmox-lvm-encrypted-sas-scratch
# (the restored data includes personal data, so an encrypted class; its
# reclaim policy is Delete, so the volume goes with the Cluster. On the Retain
# class it stayed behind as a Released PV holding SAS pool space) and replays up to a week of WAL.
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

# ── Hourly marker ──

# verify_probe's password (Vault static role pg-verify-probe, rotated on
# Tuesdays); the role owns the verify_probe database.
resource "kubernetes_manifest" "pg_wal_marker_creds" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "pg-wal-marker-creds"
      namespace = kubernetes_namespace.dbaas.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { name = "vault-database", kind = "ClusterSecretStore" }
      target          = { name = "pg-wal-marker-creds" }
      data = [{
        secretKey = "PGPASSWORD"
        remoteRef = { key = "static-creds/pg-verify-probe", property = "password" }
      }]
    }
  }
}

resource "kubernetes_cron_job_v1" "pg_wal_marker" {
  metadata {
    name      = "pg-wal-marker"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  spec {
    schedule                      = "17 * * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 2
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "pg-wal-marker" }
          }
          spec {
            priority_class_name = var.restart_group.class
            restart_policy      = "Never"
            container {
              name = "marker"
              # The cluster's own image: psql of the same major, already on the nodes.
              image   = var.pg_cluster_v18_image
              command = ["psql", "-v", "ON_ERROR_STOP=1", "-c", "CREATE TABLE IF NOT EXISTS wal_restore_marker (ts timestamptz PRIMARY KEY DEFAULT now())", "-c", "INSERT INTO wal_restore_marker DEFAULT VALUES", "-c", "DELETE FROM wal_restore_marker WHERE ts < now() - interval '35 days'"]
              env {
                name  = "PGHOST"
                value = "pg-cluster-v18-rw.dbaas.svc.cluster.local"
              }
              env {
                name  = "PGUSER"
                value = "verify_probe"
              }
              env {
                name  = "PGDATABASE"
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
                    name = "pg-wal-marker-creds"
                    key  = "PGPASSWORD"
                  }
                }
              }
              resources {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { memory = "64Mi" }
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
  depends_on = [kubernetes_manifest.pg_wal_marker_creds]
}

# ── Weekly restore test ──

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
  }
}

resource "kubernetes_cron_job_v1" "pg_restore_test" {
  metadata {
    name      = "pg-restore-test"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  spec {
    schedule                      = "0 10 * * 4"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 2
    failed_jobs_history_limit     = 2
    job_template {
      metadata {}
      spec {
        # One attempt: a failed run pushes pg_restore_test_success 0
        # (PGRestoreTestFailed) and cleans up; next Thursday tries again.
        backoff_limit           = 0
        active_deadline_seconds = 14400
        template {
          metadata {
            labels = { app = "pg-restore-test" }
          }
          spec {
            priority_class_name  = var.restart_group.class
            service_account_name = kubernetes_service_account_v1.pg_restore_test.metadata[0].name
            restart_policy       = "Never"
            container {
              name    = "test"
              image   = "bitnami/kubectl:latest@sha256:dcd171e373cc4d94003388f7f63aa95a67ec17aef68cdb65f122ee324d72da3f"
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
}
