# Cloud's reconciler (src/entrypoints/reconciler.ts in the cloud repo, image
# ghcr.io/viktorbarzin/cloud-reconciler, the Dockerfile's `reconciler`
# target). It claims reconcile jobs from the `cloud` database and applies each
# Project with OpenTofu, as service account cloud-reconciler (main.tf; its
# rights are in access_rules.tf). Env and credential files are in
# deploy_rules.tf; docs/architecture/cloud.md has the credentials table and
# docs/runbooks/cloud.md the operations.

locals {
  cloud_reconciler_labels = { app = local.cloud_reconciler }
  cloud_reconciler_mounts = { for f in local.cloud_reconciler_files : f.mount => f.secret... }
  # One volume per Secret, each mounted as a directory (no subPath), so the
  # kubelet refreshes the files when ESO writes a rotated value.
  cloud_reconciler_volumes = {
    for mount, secrets in local.cloud_reconciler_mounts : secrets[0] => {
      mount    = mount
      items    = [for f in local.cloud_reconciler_files : { key = f.secret_key, path = f.key } if f.secret == secrets[0]]
      optional = alltrue([for f in local.cloud_reconciler_files : try(f.optional, false) if f.secret == secrets[0]])
    }
  }
  # metrics port: the image's METRICS_PORT default.
  cloud_reconciler_metrics_port = 9090
  # A job runs init, plan and apply, each up to RECONCILE_STEP_TIMEOUT_SECONDS
  # (1200), then the rollout check (180). On SIGTERM the reconciler finishes
  # the running jobs (one per worker, in parallel), so a Reloader restart, a pod delete or a CI rollout never
  # cuts an apply short. A drain or eviction with a shorter grace period does
  # (the automated node upgrade drains with --grace-period=300): the job stays
  # `running` until RECONCILE_STALE_SECONDS, is requeued and resumes from the
  # OpenTofu state.
  cloud_reconciler_grace_seconds = 3 * 1200 + 180
}

# CLOUD_STATE_URL and POSTGRES_PROVISIONER_PASSWORD from the Vault database
# engine (static roles pg-cloud-state and pg-cloud-provisioner, rotated on
# Tuesdays at 10:17; stacks/vault cloud.tf). The db-rotation-watcher
# force-syncs vault-database ExternalSecrets after a rotation.
resource "kubernetes_manifest" "reconciler_postgres" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "${local.cloud_reconciler}-postgres"
      namespace = module.console.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "${local.cloud_reconciler}-postgres"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            # The pg backend and the state-schema drop take a URL; the worker
            # decodes the password from it (decodeURIComponent).
            "state-url"            = "postgres://cloud_state:{{ .state_password | urlquery }}@${var.postgresql_host}:5432/cloud_state?sslmode=require"
            "provisioner-password" = "{{ .provisioner_password }}"
          }
        }
      }
      data = [
        { secretKey = "state_password", remoteRef = { key = "static-creds/pg-cloud-state", property = "password" } },
        { secretKey = "provisioner_password", remoteRef = { key = "static-creds/pg-cloud-provisioner", property = "password" } },
      ]
    }
  }
  depends_on = [module.console]
}

# REGISTRY_TOKEN: the image pull token in secret/cloud/system
# (ghcr_pull_token, written by stacks/authentik cloud-apps.tf), which the
# reconciler copies into each Project's pull secret. Since 2026-11-17 a
# read:packages-only token (cloud B08b; docs/runbooks/cloud.md, "Turning
# builds on").
resource "kubernetes_manifest" "reconciler_registry" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "${local.cloud_reconciler}-registry"
      namespace = module.console.namespace
    }
    spec = {
      # Minutes, not an hour: a new ghcr_pull_token reaches every Project only
      # after the reconciler sees it (Cloud re-applies every Project when the
      # token's sha256 changes). One key, so the polling costs Vault little.
      refreshInterval = "2m"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "${local.cloud_reconciler}-registry"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "token", remoteRef = { key = "cloud/system", property = "ghcr_pull_token" } },
      ]
    }
  }
  depends_on = [module.console]
}

# M5: GITHUB_DISPATCH_TOKEN, GITHUB_OWNER_READ_TOKEN, FORGEJO_READ_TOKEN,
# FORGEJO_ADMIN_TOKEN and SECRETS_PRIVATE_KEY from secret/cloud/system
# (local.cloud_reconciler_system_keys in deploy_rules.tf), and the keys added
# since. AUTHENTIK_TOKEN is not among them: it has its own path
# (reconciler_authentik below). The tokens do not
# exist until Viktor makes them (docs/runbooks/cloud.md, "Turn on builds"):
# dataFrom extract reads whatever the secret holds, and the template renders
# a missing key as an empty file, which the reconciler treats as unset. A
# `data` entry per key would fail the whole sync while one key is missing.
resource "kubernetes_manifest" "reconciler_system" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.cloud_reconciler_system_secret
      namespace = module.console.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.cloud_reconciler_system_secret
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = local.cloud_reconciler_system_template
        }
      }
      dataFrom = [{ extract = { key = "cloud/system" } }]
    }
  }
  depends_on = [module.console]
}

# B26: GARAGE_ADMIN_TOKEN, Garage's admin token, which only the reconciler
# holds (buckets, keys, quotas, usage). Its own Vault path,
# secret/cloud/garage, written by stacks/garage: never secret/cloud/system,
# which stacks/authentik rewrites keeping only its carry list. Until that
# path exists this ExternalSecret does not sync, the Secret is missing and
# the reconciler starts without the file (local.cloud_reconciler_volumes).
resource "kubernetes_manifest" "reconciler_garage" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "${local.cloud_reconciler}-garage"
      namespace = module.console.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "${local.cloud_reconciler}-garage"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "admin-token", remoteRef = { key = "cloud/garage", property = "admin_token" } },
      ]
    }
  }
  depends_on = [module.console]
}

# Domain Grants (cloud spec 001-grants, I12, BD22): CLOUDFLARE_DNS_TOKEN, the
# Cloudflare token that edits DNS records in the custom zones of
# local.cloud_zones only. Its own Vault path, secret/cloud/cloudflare-dns
# (key token), written by stacks/cloudflared, never secret/cloud/system.
# Until that path exists this ExternalSecret does not sync, the Secret is
# missing and the reconciler starts without the file
# (local.cloud_reconciler_volumes), so Cloud makes no domain record.
resource "kubernetes_manifest" "reconciler_cloudflare_dns" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "${local.cloud_reconciler}-cloudflare-dns"
      namespace = module.console.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "${local.cloud_reconciler}-cloudflare-dns"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "token", remoteRef = { key = "cloud/cloudflare-dns", property = "token" } },
      ]
    }
  }
  depends_on = [module.console]
}

# App sign-in (cloud spec 002-app-sign-in, D33): AUTHENTIK_TOKEN, the key of
# Authentik service account cloud-reconciler, which only the reconciler
# holds. Its own Vault path, secret/cloud/reconciler-authentik (field
# token), written by stacks/authentik (cloud-reconciler.tf,
# module.cloud_reconciler_token), never secret/cloud/system: the reconciler
# image before spec 002 reads all of cloud/system as a data source into
# every Project's OpenTofu state, so a rollback must not find the key
# there. Until that path exists this ExternalSecret does not sync, the
# Secret is missing and the reconciler starts without the file
# (local.cloud_reconciler_volumes).
resource "kubernetes_manifest" "reconciler_authentik" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "${local.cloud_reconciler}-authentik"
      namespace = module.console.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "${local.cloud_reconciler}-authentik"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "token", remoteRef = { key = "cloud/reconciler-authentik", property = "token" } },
      ]
    }
  }
  depends_on = [module.console]
}

resource "kubernetes_deployment" "reconciler" {
  # CI owns rollouts (CI_SETS_IMAGE); the first apply may come before the
  # first image.
  wait_for_rollout = false

  metadata {
    name      = local.cloud_reconciler
    namespace = module.console.namespace
    labels    = merge(local.cloud_reconciler_labels, { tier = local.tiers.aux })
    annotations = {
      # A rotated cloud_state or cloud_provisioner password, pull token or
      # secret/cloud/system key restarts the pod, which finishes its running
      # job first. The Postgres and registry files are also read again on
      # every job. cloud-db-creds is left out, as in the
      # console: the pool reads the password file on every new connection.
      "secret.reloader.stakater.com/reload" = join(",", local.cloud_reconciler_reload)
    }
  }

  spec {
    # One replica with RECONCILER_WORKERS (2) workers inside: two workers
    # hold at most 9 of cloud_provisioner's CONNECTION LIMIT 10 (stacks/dbaas
    # cloud_postgres.tf, B15), and Recreate never runs two replicas.
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.cloud_reconciler_labels
    }

    template {
      metadata {
        labels = local.cloud_reconciler_labels
      }

      spec {
        priority_class_name  = local.rg.class
        service_account_name = local.cloud_reconciler_sa
        # The API token for Kubernetes (OpenTofu's kubernetes provider,
        # TakenHosts, the rollout check) and for the Vault login as role
        # cloud-reconciler.
        automount_service_account_token  = true
        termination_grace_period_seconds = local.cloud_reconciler_grace_seconds

        image_pull_secrets {
          name = "ghcr-credentials"
        }

        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
          fs_group        = 10001
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = "reconciler"
          image = "ghcr.io/viktorbarzin/cloud-reconciler:${var.image_tag}"

          port {
            name           = "metrics"
            container_port = local.cloud_reconciler_metrics_port
          }

          dynamic "env" {
            for_each = local.cloud_reconciler_env
            content {
              name  = env.value.name
              value = env.value.value
            }
          }

          dynamic "volume_mount" {
            for_each = local.cloud_reconciler_volumes
            content {
              name       = volume_mount.key
              mount_path = volume_mount.value.mount
              read_only  = true
            }
          }
          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }
          # The Homelab Service list (cloud spec 001-grants, I1) at
          # HOMELAB_SERVICES_FILE (deploy_rules.tf).
          volume_mount {
            name       = "homelab-services"
            mount_path = local.cloud_homelab_services_mount
            read_only  = true
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }

          # No probes: the work loop has no health endpoint, and /metrics
          # answers even while a job runs for minutes. A crash restarts the
          # pod; a hang shows as CloudReconcileQueueStuck.

          # One worker peaked at 496 MiB over the 7 days to 2026-11-16
          # (container_memory_working_set_bytes); two run two OpenTofu
          # processes with the kubernetes, vault, postgresql and random
          # providers at once (B24).
          resources {
            requests = { cpu = "100m", memory = "512Mi" }
            limits   = { memory = "1536Mi" }
          }
        }

        dynamic "volume" {
          for_each = local.cloud_reconciler_volumes
          content {
            name = volume.key
            secret {
              secret_name  = volume.key
              default_mode = "0440"
              # A Secret whose every file is optional (the Garage token,
              # B26) may be missing: the pod starts without it.
              optional = volume.value.optional
              dynamic "items" {
                for_each = volume.value.items
                content {
                  key  = items.value.key
                  path = items.value.path
                }
              }
            }
          }
        }
        # Each job's working directory (tofu init, plan files). The
        # providers are linked from the image's read-only mirror, not copied.
        volume {
          name = "tmp"
          empty_dir {
            size_limit = "2Gi"
          }
        }
        # A directory, not subPath, so the kubelet refreshes the file when
        # the list changes.
        volume {
          name = "homelab-services"
          config_map {
            name         = kubernetes_config_map_v1.cloud_homelab_services.metadata[0].name
            default_mode = "0444"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by the cloud repo's CI
    ]
    precondition {
      condition     = local.cloud_database_url == module.console.database_url
      error_message = "The reconciler's DATABASE_URL (local.cloud_database_url) differs from the console's (module.console.database_url)."
    }
  }

  depends_on = [
    kubernetes_manifest.reconciler_postgres,
    kubernetes_manifest.reconciler_registry,
    kubernetes_manifest.reconciler_system,
    kubernetes_manifest.reconciler_garage,
    kubernetes_manifest.reconciler_cloudflare_dns,
    kubernetes_manifest.reconciler_authentik,
    kubernetes_cluster_role_binding.cloud_reconciler,
  ]
}

# Only for the scrape: prometheus.io annotations on a Service are what the
# kubernetes-service-endpoints job reads.
resource "kubernetes_service" "reconciler" {
  metadata {
    name      = local.cloud_reconciler
    namespace = module.console.namespace
    labels    = local.cloud_reconciler_labels
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = tostring(local.cloud_reconciler_metrics_port)
    }
  }
  spec {
    type     = "ClusterIP"
    selector = local.cloud_reconciler_labels
    port {
      name        = "metrics"
      port        = local.cloud_reconciler_metrics_port
      target_port = local.cloud_reconciler_metrics_port
    }
  }
}

# Nothing calls the reconciler; only Prometheus reads /metrics.
resource "kubernetes_network_policy_v1" "reconciler" {
  metadata {
    name      = "${local.cloud_reconciler}-ingress"
    namespace = module.console.namespace
  }
  spec {
    pod_selector {
      match_labels = local.cloud_reconciler_labels
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "monitoring"
          }
        }
      }
      ports {
        port     = tostring(local.cloud_reconciler_metrics_port)
        protocol = "TCP"
      }
    }
  }
}
