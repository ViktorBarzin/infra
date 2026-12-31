variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }

locals {
  # Created and labelled by stacks/vault, not here. See the removed block below.
  namespace = "plotting-book"
  # Must match the restart-group label stacks/vault puts on this namespace (3-nice-to-have).
  rg = local.restart_groups.nice_to_have
}
# The plotting-book namespace is owned by stacks/vault, NOT here.
#
# It was declared in both places, so both states held the same object
# (kubernetes_namespace.plotting-book here, and
# kubernetes_namespace.user_namespace["plotting-book"] there) and the two took
# turns rewriting its labels on every apply. That is what kept this stack on the
# differing list in code-yizt.
#
# vault owns it because that is where namespace-owners come from: its
# user_namespace resource iterates every namespace-owner in the k8s_users map, and
# it also creates the user-quota ResourceQuota this namespace has carried since
# 2026-02 plus the resource-governance/custom-quota=true label that stops Kyverno
# generating a second, competing quota beside it. Applying THIS stack's version
# stripped that label and moved the drift onto stacks/vault instead of resolving
# it.
#
# The two labels this declaration added and vault's does not are both dead:
#   istio-injection = "disabled"  — no istio is installed on this cluster at all
#                                   (0 namespaces, 0 pods, verified 2026-09-03)
#   keel.sh/enrolled = "true"     — never reached the live namespace; Keel
#                                   itself was retired in 2026-10
# so nothing observable changes by dropping them.
#
# Ordering is safe without a depends_on: terragrunt.hcl already declares
# dependency "vault", so the namespace exists before this stack applies.
#
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "plotting-book-secrets"
      namespace = "plotting-book"
    }
    spec = {
      refreshInterval = "1h"
      # The namespace's own store: reads only secret/<namespace>
      # (stacks/external-secrets/tenant.tf). vault-kv refuses tenant
      # namespaces since 2026-11-15.
      secretStoreRef = {
        name = "vault-tenant"
        kind = "SecretStore"
      }
      target = {
        name = "plotting-book-secrets"
      }
      dataFrom = [{
        extract = {
          key = "plotting-book"
        }
      }]
    }
  }
}

resource "kubernetes_persistent_volume_claim" "plotting-book-data" {
  metadata {
    name      = "plotting-book-data-proxmox"
    namespace = local.namespace
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm"
    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this, every TF apply tries to revert
    # to the spec value, K8s rejects the shrink, and the PVC ends up
    # in Terminating-but-in-use limbo.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

resource "kubernetes_deployment" "plotting-book" {
  metadata {
    name      = "plotting-book"
    namespace = local.namespace
    labels = {
      app  = "plotting-book"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  lifecycle {
    # DRIFT_WORKAROUND: CI pipeline owns image tag (kubectl set image from Woodpecker/GHA). Reviewed 2026-04-18.
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: Anca's CI deploys this image, outside Renovate
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "plotting-book"
      }
    }
    template {
      metadata {
        labels = {
          app = "plotting-book"
        }
      }
      spec {
        priority_class_name = local.rg.class
        # Pull the PRIVATE ghcr image. The ghcr-credentials secret is cloned
        # into this namespace by the Kyverno generate policy in stacks/kyverno
        # (plotting-book is on its ghcr_private_namespaces allowlist).
        image_pull_secrets {
          name = "ghcr-credentials"
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.plotting-book-data.metadata[0].name
          }
        }
        container {
          # Baseline only — CI owns the live tag (GHA in Anca's repo builds
          # ghcr.io/passionprojectsanca/book-plotter:vX.Y.Z, Woodpecker repo 43
          # set-images it; see ignore_changes above). :latest is pushed by the
          # same GHA build, so a from-scratch apply starts on current code.
          # PRIVATE package — pulled via the ghcr-credentials secret below.
          image = "ghcr.io/passionprojectsanca/book-plotter:latest"
          name  = "plotting-book"
          env {
            name = "SESSION_SECRET"
            value_from {
              secret_key_ref {
                name = "plotting-book-secrets"
                key  = "session_secret"
              }
            }
          }
          env {
            name = "GOOGLE_CLIENT_ID"
            value_from {
              secret_key_ref {
                name = "plotting-book-secrets"
                key  = "google_client_id"
              }
            }
          }
          env {
            name = "GOOGLE_CLIENT_SECRET"
            value_from {
              secret_key_ref {
                name = "plotting-book-secrets"
                key  = "google_client_secret"
              }
            }
          }
          env {
            name  = "GOOGLE_CALLBACK_URL"
            value = "https://plotting-book.viktorbarzin.me/api/auth/google/callback"
          }
          env {
            name  = "DB_PATH"
            value = "/data/database.sqlite"
          }
          # Product events and errors (telemetry.tf, infra ADR-0041). Without
          # TELEMETRY_WRITE_KEY the app sends nothing; optional so the pod
          # starts before the Secret exists.
          env {
            name  = "TELEMETRY_HOST"
            value = "http://event-pipeline.rybbit.svc.cluster.local"
          }
          env {
            name  = "TELEMETRY_ENVIRONMENT"
            value = "production"
          }
          env {
            name = "TELEMETRY_WRITE_KEY"
            value_from {
              secret_key_ref {
                name     = local.telemetry_secret
                key      = "write_key"
                optional = true
              }
            }
          }
          env {
            name = "SENTRY_DSN"
            value_from {
              secret_key_ref {
                name     = local.telemetry_secret
                key      = "sentry_dsn"
                optional = true
              }
            }
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          port {
            container_port = 3001
          }
          # /api/health: the app's JSON health route, no login (other paths are the SPA fallback).
          readiness_probe {
            http_get {
              path = "/api/health"
              port = 3001
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          resources {
            requests = {
              memory = "128Mi"
              cpu    = "10m"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_service" "plotting-book" {
  metadata {
    name      = "plotting-book"
    namespace = local.namespace
    labels = {
      "app" = "plotting-book"
    }
  }

  spec {
    selector = {
      app = "plotting-book"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 3001
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  auth   = "required"
  # Anca owns and uses this app and is not an admin, so Home Users reach it
  # (ADR-0031). Listed in stacks/authentik/forward-auth-apps.json too.
  allowed_groups = ["Home Users", "Home Server Admins"]
  # ADR-0026 / code-6m20: this was an auth-grey host. Nothing about the app
  # needs the direct path. It is a text-only interactive-fiction UI behind
  # Authentik, so no large bodies and no long-held requests. Proxied rides
  # the zone-wide wildcard CNAME (ADR-0021) and creates no A/AAAA record,
  # which takes the WAN IP out of public DNS for this name.
  dns_type        = "proxied"
  namespace       = local.namespace
  name            = "plotting-book"
  tls_secret_name = var.tls_secret_name

  custom_content_security_policy = "default-src 'self' blob: data:; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline' 'unsafe-eval' blob:; worker-src 'self' blob:; connect-src 'self' blob: https://accounts.google.com; form-action 'self' https://accounts.google.com; frame-ancestors 'self' *.viktorbarzin.me viktorbarzin.me"
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Plotting Book"
    "gethomepage.dev/description"  = "Interactive fiction"
    "gethomepage.dev/icon"         = "mdi-book-open-variant"
    "gethomepage.dev/group"        = "Media & Entertainment"
    "gethomepage.dev/pod-selector" = ""
  }
}

# -----------------------------------------------------------------------------
# Backup — Weekly SQLite backup to NFS
# -----------------------------------------------------------------------------

module "nfs_plotting_book_backup_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "plotting-book-backup-host"
  namespace          = local.namespace
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/plotting-book-backup"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_cron_job_v1" "plotting_book_backup" {
  metadata {
    name      = "plotting-book-backup"
    namespace = local.namespace
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "sunday" means every night that is a Sunday (UTC).
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "sunday"
    }
  }
  spec {
    concurrency_policy        = "Replace"
    failed_jobs_history_limit = 3
    schedule                  = "0 3 * * 0"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    starting_deadline_seconds     = 10
    successful_jobs_history_limit = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 3
        ttl_seconds_after_finished = 10
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            affinity {
              pod_affinity {
                required_during_scheduling_ignored_during_execution {
                  label_selector {
                    match_labels = {
                      app = "plotting-book"
                    }
                  }
                  topology_key = "kubernetes.io/hostname"
                }
              }
            }
            container {
              name  = "plotting-book-backup"
              image = "docker.io/library/alpine:3.25"
              command = ["/bin/sh", "-c", <<-EOT
                set -euxo pipefail
                apk add --no-cache sqlite
                now=$(date +"%Y_%m_%d_%H_%M")
                mkdir -p /backup/$now
                sqlite3 /data/database.sqlite ".backup /backup/$now/database.sqlite"
                # Rotate — 30 day retention
                find /backup -maxdepth 1 -mindepth 1 -type d -mtime +30 -exec rm -rf {} +
                echo "Backup complete: $now"
              EOT
              ]
              volume_mount {
                name       = "data"
                mount_path = "/data"
                read_only  = true
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
              resources {
                requests = {
                  memory = "32Mi"
                  cpu    = "10m"
                }
                limits = {
                  memory = "64Mi"
                }
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.plotting-book-data.metadata[0].name
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_plotting_book_backup_host.claim_name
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

# Sealed Secrets — encrypted secrets safe to commit to git
resource "kubernetes_manifest" "sealed_secrets" {
  for_each = fileset(path.module, "sealed-*.yaml")
  manifest = yamldecode(file("${path.module}/${each.value}"))
}
