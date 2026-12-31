variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "postgresql_host" { type = string }


locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "linkwarden" {
  metadata {
    name = "linkwarden"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "linkwarden-secrets"
      namespace = "linkwarden"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "linkwarden-secrets"
      }
      dataFrom = [{
        extract = {
          key = "linkwarden"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.linkwarden]
}

# DB credentials from Vault database engine (rotated every 24h)
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "linkwarden-db-creds"
      namespace = "linkwarden"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "linkwarden-db-creds"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            DATABASE_URL = "postgresql://linkwarden:{{ .password }}@${var.postgresql_host}:5432/linkwarden"
            DB_PASSWORD  = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-linkwarden"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.linkwarden]
}

# NEXTAUTH_SECRET signs the session cookies. Generated into Vault
# (secret/generated/linkwarden/nextauth) with a write-only argument, so no
# state holds it; ESO copies it into the Secret linkwarden-nextauth. Bumping
# wo_version signs everyone out.
module "nextauth_secret" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/linkwarden/nextauth"
  keys       = { NEXTAUTH_SECRET = { length = 48 } }
  wo_version = 1
  external_secret = {
    namespace = kubernetes_namespace.linkwarden.metadata[0].name
    name      = "linkwarden-nextauth"
  }
}

# Migrated to module.nextauth_secret on 2026-12-07 without a new value: the
# old random_string seeded Vault first.
removed {
  from = random_string.secret
  lifecycle {
    destroy = false
  }
}

# Page archives (PDF / screenshot / readable JSON / single-file HTML).
# Linkwarden keeps only the *path* to each artifact in Postgres and writes the
# bytes to STORAGE_FOLDER, so without a volume every archive lived on the
# container's ephemeral overlay and was lost on each pod restart while the app
# kept re-generating them.
# Encrypted class: saved bookmarks + their full page contents are personal
# browsing history (sensitive data -> proxmox-lvm-encrypted per the storage
# decision rule in docs/agents/storage-backup.md).
# NO backup CronJob deliberately: archives are DERIVED data, regenerable from
# the URLs in Postgres (which the nightly per-db pg_dump already covers). Same
# rationale as the regenerable stores excluded from nfs-mirror.
resource "kubernetes_persistent_volume_claim" "archives" {
  wait_until_bound = false
  metadata {
    name      = "linkwarden-archives-encrypted"
    namespace = kubernetes_namespace.linkwarden.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "10Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "2Gi"
      }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and PVCs
    # can't shrink; without this every apply tries to revert the size.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

# Hand database `linkwarden` to the `linkwarden` role. The database was
# created by hand owned by `postgres`, so `linkwarden` owned its tables but had
# no CREATE on schema public (PostgreSQL 15+ grants CREATE there only to the
# database owner, via pg_database_owner). v2.16.3's Prisma migration
# 20260602155952_add_uuid_to_user_model failed on that with "permission denied
# for schema public" (42501). Every other app database on pg-cluster is owned by
# its app role; this brings linkwarden in line. Idempotent, and re-runs only
# when the SQL changes (the Job name carries its hash). Same shape as
# uptime-kuma's pg_probe_role Job.
locals {
  db_owner_sql = <<-SQL
    ALTER DATABASE linkwarden OWNER TO linkwarden;
  SQL
}

# The Job's Secret: the Postgres root password from secret/platform and the
# SQL. ESO renders it, so the stack holds no password (ADR-0046).
resource "kubernetes_manifest" "db_owner_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "linkwarden-db-owner"
      namespace = "linkwarden"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "linkwarden-db-owner"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          data = {
            # In secret/platform, dbaas_postgresql_root_password is the
            # Postgres one (dbaas_root_password there is MySQL's).
            ROOT_PASSWORD = "{{ .root_password }}"
            "owner.sql"   = local.db_owner_sql
          }
        }
      }
      data = [{
        secretKey = "root_password"
        remoteRef = {
          key      = "platform"
          property = "dbaas_postgresql_root_password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.linkwarden]
}

# Adopted by the ExternalSecret above on 2026-12-07 with the same data hash.
removed {
  from = kubernetes_secret.db_owner
  lifecycle {
    destroy = false
  }
}

resource "kubernetes_job" "db_owner" {
  metadata {
    name      = "linkwarden-db-owner-${substr(sha256(local.db_owner_sql), 0, 8)}"
    namespace = kubernetes_namespace.linkwarden.metadata[0].name
  }
  spec {
    backoff_limit = 3
    template {
      metadata {}
      spec {
        restart_policy = "Never"
        container {
          name    = "owner"
          image   = "docker.io/library/postgres:19.0-alpine"
          command = ["sh", "-c", "psql -v ON_ERROR_STOP=1 -f /sql/owner.sql && echo 'linkwarden owns its database'"]
          env {
            name  = "PGHOST"
            value = "pg-cluster-rw.dbaas.svc.cluster.local"
          }
          env {
            name  = "PGUSER"
            value = "root"
          }
          env {
            name  = "PGDATABASE"
            value = "postgres"
          }
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = "linkwarden-db-owner"
                key  = "ROOT_PASSWORD"
              }
            }
          }
          volume_mount {
            name       = "sql"
            mount_path = "/sql"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }
        volume {
          name = "sql"
          secret {
            secret_name = "linkwarden-db-owner"
            items {
              key  = "owner.sql"
              path = "owner.sql"
            }
          }
        }
      }
    }
  }
  # The deployment depends on this Job, so the new image's migrations never
  # start before the ownership change lands. Fails the apply within 2 minutes
  # if CNPG is unreachable.
  wait_for_completion = true
  timeouts {
    create = "2m"
  }
  depends_on = [kubernetes_manifest.db_owner_external_secret]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno injects dns_config (ndots=2).
    ignore_changes = [spec[0].template[0].spec[0].dns_config]
  }
}

resource "kubernetes_deployment" "linkwarden" {
  metadata {
    name      = "linkwarden"
    namespace = kubernetes_namespace.linkwarden.metadata[0].name
    labels = {
      app  = "linkwarden"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      # RWO archive volume — a rolling update would deadlock on the new pod
      # waiting for a volume the old pod still holds.
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "linkwarden"
      }
    }
    template {
      metadata {
        labels = {
          app = "linkwarden"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          image = "ghcr.io/linkwarden/linkwarden:v2.18.0"
          name  = "linkwarden"

          port {
            container_port = 3000
          }
          # /: Linkwarden's public login page; it has no health endpoint.
          readiness_probe {
            http_get {
              path = "/"
              port = 3000
            }
            initial_delay_seconds = 30
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          env {
            name = "DATABASE_URL"
            value_from {
              secret_key_ref {
                name = "linkwarden-db-creds"
                key  = "DATABASE_URL"
              }
            }
          }
          env {
            name  = "NEXT_PUBLIC_AUTHENTIK_ENABLED"
            value = "true"
          }
          # Sign-in is Authentik only (ADR-0042: Linkwarden is a Home Users
          # app). The ingress is auth = "app", so without these two the public
          # /register page and POST /api/v1/users let anyone create a local
          # account. Accounts arrive through the Authentik button instead.
          env {
            name  = "NEXT_PUBLIC_DISABLE_REGISTRATION"
            value = "true"
          }
          env {
            name  = "NEXT_PUBLIC_CREDENTIALS_ENABLED"
            value = "false"
          }
          # Absolute path so archives land on the PVC below rather than the
          # app's working directory. Linkwarden resolves this with path.join(),
          # which preserves an absolute value; its default is the RELATIVE
          # "data", i.e. /data/data inside the image's source tree.
          env {
            name  = "STORAGE_FOLDER"
            value = "/storage"
          }
          env {
            name = "NEXTAUTH_SECRET"
            value_from {
              secret_key_ref {
                name = module.nextauth_secret.secret_name
                key  = "NEXTAUTH_SECRET"
              }
            }
          }
          env {
            name  = "NEXTAUTH_URL"
            value = "https://linkwarden.viktorbarzin.me/api/v1/auth"
          }
          env {
            name  = "AUTHENTIK_ISSUER"
            value = "https://authentik.viktorbarzin.me/application/o/linkwarden"
          }
          env {
            name = "AUTHENTIK_CLIENT_ID"
            value_from {
              secret_key_ref {
                name = "linkwarden-secrets"
                key  = "authentik_client_id"
              }
            }
          }
          env {
            name = "AUTHENTIK_CLIENT_SECRET"
            value_from {
              secret_key_ref {
                name = "linkwarden-secrets"
                key  = "authentik_client_secret"
              }
            }
          }
          volume_mount {
            name       = "archives"
            mount_path = "/storage"
          }
          resources {
            requests = {
              cpu    = "50m"
              memory = "1Gi"
            }
            limits = {
              memory = "1280Mi"
            }
          }
        }
        volume {
          name = "archives"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.archives.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      # Stakater Reloader stamps this on every secret-triggered restart. The
      # 2026-08-14 switch to reloadStrategy = annotations (stacks/reloader) moved
      # the marker onto this pod-template annotation on the expectation that
      # Terraform does not manage it, but it does wherever the pod template
      # declares annotations, so it planned as a removal on every run.
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
  # v2.16.3 migrations need CREATE on schema public; see kubernetes_job.db_owner.
  depends_on = [kubernetes_job.db_owner]
}
resource "kubernetes_service" "linkwarden" {
  metadata {
    name      = "linkwarden"
    namespace = kubernetes_namespace.linkwarden.metadata[0].name
    labels = {
      app = "linkwarden"
    }
  }

  spec {
    selector = {
      app = "linkwarden"
    }
    port {
      name        = "linkwarden"
      port        = 80
      target_port = 3000
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "app": Linkwarden uses NextAuth (NEXTAUTH_SECRET/URL set above)
  # and exposes /api/* for its mobile clients. Authentik forward-auth would
  # 302 those callers; app-level NextAuth gates users.
  auth            = "app"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.linkwarden.metadata[0].name
  name            = "linkwarden"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Linkwarden"
    "gethomepage.dev/description"  = "Bookmark manager"
    "gethomepage.dev/icon"         = "linkwarden.png"
    "gethomepage.dev/group"        = "Productivity"
    "gethomepage.dev/pod-selector" = ""
    "gethomepage.dev/widget.type"  = "linkwarden"
    "gethomepage.dev/widget.url"   = "http://linkwarden.linkwarden.svc.cluster.local"
    # A placeholder that Homepage fills from its HOMEPAGE_VAR_* env (ExternalSecret
    # homepage-widget-secrets in stacks/homepage), so no state holds the key.
    "gethomepage.dev/widget.key" = "{{HOMEPAGE_VAR_LINKWARDEN_KEY}}"
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
