# Event pipeline (ADR-0041): Vector receives Segment-spec Product events,
# checks them against the telemetry standard, and fans them out to Rybbit,
# the events_raw store and (for rejects) Loki. Config and unit tests live in
# files/vector.yaml.

locals {
  # Instrumented apps: name -> production host. The host is the hostname
  # Rybbit records for server and Android events, which carry no page URL.
  # Each needs a key in Vault secret/rybbit `write_keys` (JSON, app -> key).
  analytics_apps = {
    "blog"            = "viktorbarzin.me"
    "chess-coach"     = "chess.viktorbarzin.me"
    "cloud"           = "cloud.viktorbarzin.me"
    "health"          = "health.viktorbarzin.me"
    "jobs"            = "jobs.viktorbarzin.me"
    "kms"             = "kms.viktorbarzin.me"
    "nextcloud-todos" = "nextcloud-todos.viktorbarzin.me"
    "offline-reader"  = "offline-reader.viktorbarzin.me"
    "pages"           = "pages.viktorbarzin.me"
    "plotting-book"   = "plotting-book.viktorbarzin.me"
    "priority-pass"   = "priority-pass.viktorbarzin.me"
    "reels"           = "reels.viktorbarzin.me"
    "tasks"           = "tasks.viktorbarzin.me"
    "tatkovagradina"  = "tatkovagradina.com"
    "terminal-lobby"  = "terminal.viktorbarzin.me"
    "tripit"          = "tripit.viktorbarzin.me"
    "tv"              = "tv.viktorbarzin.me"
    "vpn-portal"      = "vpn.viktorbarzin.me"
    "wrongmove"       = "wrongmove.viktorbarzin.me"
  }

  # Apps whose events go to their own Analytics site instead of `apps`
  # (secret/rybbit site_id_apps). The id is Rybbit's numeric siteId, which is
  # public: the app's pages carry it as data-site-id. tatkovagradina is a shop
  # whose pageviews and orders belong in one site (site made 2026-12-15).
  analytics_app_site_ids = {
    "tatkovagradina" = 34
  }
}

resource "kubernetes_config_map" "event_pipeline" {
  metadata {
    name      = "event-pipeline"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
  }
  data = {
    "vector.yaml" = file("${path.module}/files/vector.yaml")
  }
}

resource "kubernetes_deployment" "event_pipeline" {
  metadata {
    name      = "event-pipeline"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    labels = {
      app  = "event-pipeline"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
      # The ingress-readiness audit skips it (ingress_readiness_audit.py).
      "monitoring.viktorbarzin.me/no-http-readiness" = "Vector http_server source accepts POST only and the Vector API is off; the TCP probe on 8080 checks the listener"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "event-pipeline"
      }
    }
    template {
      metadata {
        labels = {
          app = "event-pipeline"
        }
        annotations = {
          "prometheus.io/scrape"           = "true"
          "prometheus.io/port"             = "9598"
          "prometheus.io/path"             = "/metrics"
          "dependency.kyverno.io/wait-for" = "rybbit.rybbit:80,clickhouse.rybbit:8123"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "vector"
          image = "docker.io/timberio/vector:0.63.0-debian"
          args  = ["--config", "/etc/vector/vector.yaml"]
          port {
            name           = "http"
            container_port = 8080
          }
          port {
            name           = "metrics"
            container_port = 9598
          }
          readiness_probe {
            tcp_socket {
              port = 8080
            }
            period_seconds = 10
          }
          liveness_probe {
            tcp_socket {
              port = 8080
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            failure_threshold     = 5
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/vector/vector.yaml"
            sub_path   = "vector.yaml"
          }
          volume_mount {
            name       = "keys"
            mount_path = "/etc/vector/keys"
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/lib/vector"
          }
          volume_mount {
            name       = "secrets"
            mount_path = "/etc/vector/secrets"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "25m"
              memory = "128Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.event_pipeline.metadata[0].name
          }
        }
        volume {
          name = "keys"
          secret {
            secret_name = "event-pipeline-keys"
          }
        }
        volume {
          name = "secrets"
          secret {
            secret_name = "rybbit-secrets"
            items {
              key  = "ingest_api_key"
              path = "ingest_api_key"
            }
            items {
              key  = "clickhouse_password"
              path = "clickhouse_password"
            }
          }
        }
        # Vector's data_dir (checkpoints); sink buffers are in memory.
        volume {
          name = "data"
          empty_dir {
            size_limit = "1Gi"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "event_pipeline" {
  metadata {
    name      = "event-pipeline"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    labels = {
      app = "event-pipeline"
    }
  }
  spec {
    selector = {
      app = "event-pipeline"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8080
    }
  }
}

# keys.csv, the write key table Vector checks each event against. An
# ExternalSecret renders it from Vault secret/rybbit (write_keys, JSON app ->
# key, and site_id_apps), so no state holds the keys (ADR-0046). Add an app's
# write key to Vault before its entry above: a missing key renders as
# "<no value>", and Vector then rejects that app's events.
resource "kubernetes_manifest" "event_pipeline_keys" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "event-pipeline-keys"
      namespace = kubernetes_namespace.rybbit.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "event-pipeline-keys"
        template = {
          type = "Opaque"
          data = {
            "keys.csv" = join("", concat(
              ["{{ $keys := fromJson .write_keys }}write_key,app,hostname,site_id\n"],
              [for app, host in local.analytics_apps :
              "{{ index $keys \"${app}\" }},${app},${host},${try(local.analytics_app_site_ids[app], "{{ .site_id_apps }}")}\n"],
            ))
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
        { secretKey = "site_id_apps", remoteRef = { key = "rybbit", property = "site_id_apps" } },
      ]
    }
  }
}

removed {
  from = kubernetes_secret.event_pipeline_keys
  lifecycle {
    destroy = false
  }
}
