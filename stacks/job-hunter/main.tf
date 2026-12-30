variable "image_tag" {
  type        = string
  default     = "latest"
  description = "job-hunter image tag. Use 8-char git SHA in CI; :latest only for local trials."
}

variable "postgresql_host" { type = string }

locals {
  namespace = "job-hunter"
  # Phase 3 cutover 2026-05-07 — see infra/docs/plans/2026-05-07-forgejo-registry-consolidation-plan.md.
  image = "ghcr.io/viktorbarzin/job-hunter:${var.image_tag}"
  labels = {
    app = "job-hunter"
  }
}

locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "job_hunter" {
  metadata {
    name = local.namespace
    labels = merge({
      tier              = local.tiers.aux
      "istio-injection" = "disabled"
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# App secrets — seed these in Vault before applying:
#   secret/job-hunter
#     webhook_bearer_token  — bearer for /webhook/cdio, /digest/generate, /refresh
#     cdio_api_key          — changedetection.io x-api-key (copy from
#                             `jsondecode(secret/changedetection.homepage_credentials).changedetection.api_key`)
#     smtp_username         — SMTP sender account (mailserver)
#     smtp_password         — SMTP password (mailserver)
#     digest_to_address     — where the weekly digest goes
#     digest_from_address   — From: header for the digest
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "job-hunter-secrets"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "job-hunter-secrets"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        {
          secretKey = "WEBHOOK_BEARER_TOKEN"
          remoteRef = { key = "job-hunter", property = "webhook_bearer_token" }
        },
        {
          secretKey = "CDIO_API_KEY"
          remoteRef = { key = "job-hunter", property = "cdio_api_key" }
        },
        {
          secretKey = "SMTP_USERNAME"
          remoteRef = { key = "job-hunter", property = "smtp_username" }
        },
        {
          secretKey = "SMTP_PASSWORD"
          remoteRef = { key = "job-hunter", property = "smtp_password" }
        },
        {
          secretKey = "DIGEST_TO_ADDRESS"
          remoteRef = { key = "job-hunter", property = "digest_to_address" }
        },
        {
          secretKey = "DIGEST_FROM_ADDRESS"
          remoteRef = { key = "job-hunter", property = "digest_from_address" }
        },
        {
          # Weekly above-target comp alert (job-hunter-alert CronJob). Seeded
          # from the shared workspace webhook; repoint to a dedicated channel
          # by updating secret/job-hunter slack_webhook_url.
          secretKey = "SLACK_WEBHOOK_URL"
          remoteRef = { key = "job-hunter", property = "slack_webhook_url" }
        },
      ]
    }
  }
  depends_on = [kubernetes_namespace.job_hunter]
}

# DB credentials from Vault database engine (7-day rotation).
# Template builds the asyncpg DSN consumed by the FastAPI app as DB_CONNECTION_STRING.
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "job-hunter-db-creds"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "job-hunter-db-creds"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            DB_CONNECTION_STRING = "postgresql+asyncpg://job_hunter:{{ .password }}@${var.postgresql_host}:5432/job_hunter"
            DB_PASSWORD          = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-job-hunter"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.job_hunter]
}

resource "kubernetes_deployment" "job_hunter" {
  metadata {
    name      = "job-hunter"
    namespace = kubernetes_namespace.job_hunter.metadata[0].name
    labels = merge(local.labels, {
      tier = local.tiers.aux
    })
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }

  spec {
    # Retired 2026-12-26: the Jobs app (stacks/jobs) replaced job-hunter. The
    # namespace, database and Vault entries stay until a later cleanup.
    replicas = 0
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.labels
    }

    template {
      metadata {
        labels = local.labels
      }

      spec {
        priority_class_name = local.rg.class
        image_pull_secrets {
          name = "registry-credentials"
        }
        # Private ghcr image (ADR-0002 off-infra builds) — cloned into this
        # namespace by the kyverno sync-ghcr-credentials allowlist policy.
        image_pull_secrets {
          name = "ghcr-credentials"
        }

        init_container {
          name    = "alembic-migrate"
          image   = local.image
          command = ["python", "-m", "job_hunter", "migrate"]

          env_from {
            secret_ref {
              name = "job-hunter-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "job-hunter-db-creds"
            }
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }
        }

        container {
          name  = "job-hunter"
          image = local.image

          port {
            container_port = 8080
          }

          env_from {
            secret_ref {
              name = "job-hunter-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "job-hunter-db-creds"
            }
          }

          env {
            name  = "CDIO_BASE_URL"
            value = "http://changedetection.changedetection.svc.cluster.local"
          }
          env {
            name  = "SMTP_HOST"
            value = "mailserver.mailserver.svc.cluster.local"
          }
          env {
            name  = "SMTP_PORT"
            value = "587"
          }
          env {
            name  = "JOB_HUNTER_WEBHOOK_URL"
            value = "http://job-hunter.job-hunter.svc.cluster.local:8080/webhook/cdio"
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "256Mi"
            }
            # Chromium baseline ~1Gi — matches broker-sync precedent.
            # 30d peak only 118Mi (chromium rarely launched); keep 768Mi headroom.
            limits = {
              memory = "768Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].spec[0].init_container[0].image,                              # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      # Stakater Reloader stamps this on every secret-triggered restart. The
      # 2026-08-14 switch to `reloadStrategy = annotations` (stacks/reloader)
      # moved the marker off the env list and onto this pod-template
      # annotation, on the expectation that Terraform does not manage it — but
      # it does wherever the pod template declares annotations, as here, so the
      # marker planned as a removal on every run. RELOADER_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"],
    ]
  }

  depends_on = [
    kubernetes_manifest.external_secret,
    kubernetes_manifest.db_external_secret,
  ]
}

# ClusterIP-only — job-hunter has no public UI. Webhook, digest, and refresh
# endpoints are cluster-internal (CDIO / CronJob triggers; n8n, an earlier
# caller, was removed 2026-11-10).
resource "kubernetes_service" "job_hunter" {
  metadata {
    name      = "job-hunter"
    namespace = kubernetes_namespace.job_hunter.metadata[0].name
    labels    = local.labels
  }

  spec {
    type     = "ClusterIP"
    selector = local.labels

    port {
      name        = "http"
      port        = 8080
      target_port = 8080
    }
  }
}

# ExternalSecret in the monitoring namespace mirroring the rotating
# job_hunter DB password. Grafana mounts this via envFromSecrets in
# monitoring/grafana_chart_values.yaml; the datasource ConfigMap below
# references it as $__env{JOB_HUNTER_PG_PASSWORD}. Reloader restarts
# Grafana whenever ESO updates this secret (every 7d on rotation).
resource "kubernetes_manifest" "grafana_job_hunter_db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "grafana-job-hunter-pg-creds"
      namespace = "monitoring"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "grafana-job-hunter-pg-creds"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            JOB_HUNTER_PG_PASSWORD = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-job-hunter"
          property = "password"
        }
      }]
    }
  }
}

# Grafana datasource for the job_hunter Postgres DB. Lives in the monitoring
# namespace so the grafana sidecar (label grafana_datasource=1) picks it up.
# Password is injected via $__env{...} from grafana-job-hunter-pg-creds (above).
resource "kubernetes_config_map" "grafana_job_hunter_datasource" {
  metadata {
    name      = "grafana-job-hunter-datasource"
    namespace = "monitoring"
    labels = {
      grafana_datasource = "1"
    }
  }
  data = {
    "job-hunter-datasource.yaml" = yamlencode({
      apiVersion = 1
      datasources = [{
        name   = "Job Hunter"
        type   = "postgres"
        access = "proxy"
        url    = "${var.postgresql_host}:5432"
        user   = "job_hunter"
        uid    = "job-hunter-pg"
        # Grafana 11.2+ Postgres plugin reads the DB name from jsonData.database;
        # the top-level `database` field is silently ignored by the frontend.
        jsonData = {
          database        = "job_hunter"
          sslmode         = "disable"
          postgresVersion = 1600
          timescaledb     = false
        }
        secureJsonData = {
          password = "$__env{JOB_HUNTER_PG_PASSWORD}"
        }
        editable = true
      }]
    })
  }
  depends_on = [kubernetes_manifest.grafana_job_hunter_db_external_secret]
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# rightsizing reconcile 2026-06-29: re-trigger CI apply (memory limit committed in batch 2/3 but #427 was killed mid-apply; local apply blocked on stale backend-init).
