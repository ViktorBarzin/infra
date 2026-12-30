# =============================================================================
# Immich share-link geo analytics -> Pushgateway (daily)
# =============================================================================
# "Who viewed my shared album, and from where?" — per-slug unique-visitor and
# per-country gauges computed from Traefik access logs in Loki, geolocated
# with the DB-IP Country Lite DB (CC-BY 4.0, no account/key), pushed to the
# persisted Pushgateway. Complements the "Immich Share Link Analytics" Loki
# recording rules (loki.tf), which provide the continuous opens/requests
# counters; exact unique-IP counting needs per-IP data that must NOT become
# Prometheus label cardinality, hence this job computes distincts and pushes
# only the aggregates.
#
# Deliberately DECOUPLED from the Alloy ingest path: enriching log lines with
# GeoIP at ship time would make every Alloy pod's startup depend on an mmdb
# file (external download or NFS mount) — the exact coupling the storage docs
# forbid for monitoring-critical components. A daily job that can fail without
# breaking anything is the right altitude.
#
# Each UTC day is read from Loki once and kept in the share-link-geo-days
# ConfigMap; a normal run reads only the day that just ended and sums the 30
# stored days. Until 2026-12-29 every run re-read all 30 days, 2-5.5 GB of
# Loki chunk reads each morning.
#
# Implementation follows the alert-digest pattern: stock python:3.12-alpine,
# pure-stdlib script from a ConfigMap, no pip/apk at runtime (memory id=559).
# Tests: python3 share_link_geo_test.py.
# Alert: ShareLinkGeoStale (alert_rules/application-health.yaml) fires after two
# missed dailies.
# =============================================================================

resource "kubernetes_config_map" "share_link_geo_script" {
  metadata {
    name      = "share-link-geo-script"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {
    "share_link_geo.py" = file("${path.module}/share_link_geo.py")
  }
}

# Per-day (slug, ip) counts, one key per UTC day (YYYY-MM-DD). The CronJob
# owns the content; Terraform creates it empty and then leaves it alone.
# Deleting it is safe: the next run reads the 30 days from Loki again.
resource "kubernetes_config_map_v1" "share_link_geo_days" {
  metadata {
    name      = "share-link-geo-days"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {}
  lifecycle {
    ignore_changes = [data]
  }
}

resource "kubernetes_service_account_v1" "share_link_geo" {
  metadata {
    name      = "share-link-geo"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
}

# The job may read and update only its own ConfigMap.
resource "kubernetes_role_v1" "share_link_geo_days" {
  metadata {
    name      = "share-link-geo-days"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  rule {
    api_groups     = [""]
    resources      = ["configmaps"]
    resource_names = [kubernetes_config_map_v1.share_link_geo_days.metadata[0].name]
    verbs          = ["get", "patch"]
  }
}

resource "kubernetes_role_binding_v1" "share_link_geo_days" {
  metadata {
    name      = "share-link-geo-days"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.share_link_geo_days.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.share_link_geo.metadata[0].name
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
}

resource "kubernetes_cron_job_v1" "share_link_geo" {
  metadata {
    name      = "share-link-geo"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      app  = "share-link-geo"
      tier = var.tier
    }
  }
  spec {
    concurrency_policy            = "Forbid"
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 3
    schedule                      = "45 6 * * *"
    starting_deadline_seconds     = 600
    job_template {
      metadata {}
      spec {
        # 4 retries and a 1h deadline: the wait below loops until its
        # dependencies answer (the deadline is its cap), and is skipped if
        # Kyverno itself is down.
        backoff_limit              = 4
        active_deadline_seconds    = 3600
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = {
              app = "share-link-geo"
            }
            # A host restart on 2026-10-23 ran this while Loki and DNS were
            # still starting, and it failed. Kyverno injects a wait-for init
            # container per entry, so the pod waits for them instead.
            annotations = {
              "dependency.kyverno.io/wait-for" = "loki.monitoring:3100,prometheus-prometheus-pushgateway.monitoring:9091"
            }
          }
          spec {
            priority_class_name  = var.restart_group.class
            restart_policy       = "OnFailure"
            service_account_name = kubernetes_service_account_v1.share_link_geo.metadata[0].name
            container {
              name              = "share-link-geo"
              image             = "docker.io/library/python:3.15-alpine"
              image_pull_policy = "IfNotPresent"
              command           = ["python3", "/scripts/share_link_geo.py"]
              env {
                name  = "LOKI_URL"
                value = "http://loki.monitoring.svc.cluster.local:3100"
              }
              env {
                name  = "PUSHGATEWAY_URL"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              # 30 whole UTC days (Loki itself keeps 26w since 2026-11-09),
              # each read with one 24h instant query per kind (a single 720h
              # query 504s the SingleBinary — 2026-07-06).
              env {
                name  = "WINDOW_DAYS"
                value = "30"
              }
              env {
                name  = "STATE_CONFIGMAP"
                value = kubernetes_config_map_v1.share_link_geo_days.metadata[0].name
              }
              volume_mount {
                name       = "script"
                mount_path = "/scripts"
                read_only  = true
              }
              resources {
                requests = {
                  cpu = "50m"
                  # DB-IP country table is held in memory (~700k ranges as
                  # int arrays/tuples) — comfortably under 512Mi.
                  memory = "192Mi"
                }
                limits = {
                  memory = "512Mi"
                }
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.share_link_geo_script.metadata[0].name
              }
            }
            dns_config {
              option {
                name  = "ndots"
                value = "2"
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
