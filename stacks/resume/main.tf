variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "mail_host" { type = string }

locals {
  namespace = "resume"
  app_url   = "https://resume.viktorbarzin.me"
}

locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "resume" {
  metadata {
    name = local.namespace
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
      name      = "resume-secrets"
      namespace = "resume"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "resume-secrets"
        # Merge keeps every key of secret/resume and adds smtp_pass, the
        # info@ mailbox password from the mailserver_accounts JSON.
        template = {
          engineVersion = "v2"
          mergePolicy   = "Merge"
          data = {
            smtp_pass = "{{ .mailserver_accounts | fromJson | dig \"info@viktorbarzin.me\" \"\" }}"
          }
        }
      }
      dataFrom = [{
        extract = {
          key = "resume"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.resume]
}

module "nfs_data_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "resume-data-host"
  namespace          = kubernetes_namespace.resume.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/resume"
  storage            = "1Gi"
  access_modes       = ["ReadWriteOnce"]
  storage_class_name = "nfs-pve"
}

# Reactive Resume app
resource "kubernetes_deployment" "resume" {
  metadata {
    name      = "resume"
    namespace = kubernetes_namespace.resume.metadata[0].name
    labels = {
      app  = "resume"
      tier = local.tiers.aux
      # Scale-to-zero enrollment (ADR-0022): group "resume".
      "sablier.enable" = "true"
      "sablier.group"  = "resume"
      # 5s settling delay after k8s readiness: covers Traefik endpoint-list
      # propagation so the first forwarded request never hits a 503 race.
      "sablier.ready-after" = "5s"
    }
  }
  spec {
    # Sablier-managed 0<->1 (group "resume"): first request through the
    # ingress wakes it; 3h idle parks it again.
    replicas = 0
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "resume"
      }
    }
    template {
      metadata {
        labels = {
          app = "resume"
        }
        annotations = {
          "reloader.stakater.com/search" = "true"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "resume"
          image = "amruthpillai/reactive-resume:v6.1.2"

          port {
            container_port = 3000
          }

          # Required env vars
          env {
            name  = "APP_URL"
            value = local.app_url
          }
          # Vault secret/resume database_url, synced by the resume-secrets
          # ExternalSecret. The database is created in stacks/dbaas
          # (null_resource.pg_resume_db).
          env {
            name = "DATABASE_URL"
            value_from {
              secret_key_ref {
                name = "resume-secrets"
                key  = "database_url"
              }
            }
          }
          # v6 limits auth attempts per visitor from X-Forwarded-For, which it
          # only trusts from these peers: Traefik's pod network.
          env {
            name  = "TRUSTED_PROXIES"
            value = "10.10.0.0/16"
          }
          env {
            name = "AUTH_SECRET"
            value_from {
              secret_key_ref {
                name = "resume-secrets"
                key  = "auth_secret"
              }
            }
          }

          # Server config
          env {
            name  = "TZ"
            value = "Etc/UTC"
          }

          # SMTP config for password reset emails
          env {
            name  = "SMTP_HOST"
            value = var.mail_host
          }
          env {
            name  = "SMTP_PORT"
            value = "587"
          }
          env {
            name  = "SMTP_USER"
            value = "info@viktorbarzin.me"
          }
          env {
            name = "SMTP_PASS"
            value_from {
              secret_key_ref {
                name = "resume-secrets"
                key  = "smtp_pass"
              }
            }
          }
          env {
            name  = "SMTP_FROM"
            value = "Reactive Resume <info@viktorbarzin.me>"
          }
          env {
            name  = "SMTP_SECURE"
            value = "false"
          }

          # Feature flags
          env {
            name  = "FLAG_DISABLE_SIGNUPS"
            value = "false" # toggle me
          }

          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }

          # OOMKilled at the old 64Mi on the first sablier wake (2026-07-12) —
          # reactive-resume v5 needs more to boot. Burstable, tier 4-aux.
          resources {
            requests = {
              memory = "256Mi"
              cpu    = "15m"
            }
            # v6.0.2 measured at about 307Mi after its first page render.
            limits = {
              memory = "768Mi"
            }
          }

          liveness_probe {
            http_get {
              path = "/api/health"
              port = 3000
            }
            initial_delay_seconds = 60
            period_seconds        = 30
            timeout_seconds       = 10
          }
          readiness_probe {
            http_get {
              path = "/api/health"
              port = 3000
            }
            initial_delay_seconds = 30
            period_seconds        = 10
            timeout_seconds       = 5
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_data_host.claim_name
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
      spec[0].replicas,                                                                        # SABLIER_MANAGED_REPLICAS — sablier scales 0<->1 (ADR-0022)
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "resume" {
  metadata {
    name      = "resume"
    namespace = kubernetes_namespace.resume.metadata[0].name
  }
  spec {
    selector = {
      app = "resume"
    }
    port {
      port        = 80
      target_port = 3000
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Public-facing resume page for HR/recruiters — they don't have Authentik
  # accounts. `auth = "public"` auto-binds to guest, so the page renders
  # invisibly while still being audited in Authentik's event log.
  auth            = "public"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.resume.metadata[0].name
  name            = "resume"
  tls_secret_name = var.tls_secret_name
  # Scale-to-zero pilot (ADR-0022): first request wakes the resume group,
  # 3h idle parks it. Held-request wake, no waiting page. v6 renders PDFs
  # in the browser, so the browserless printer that used to share this
  # group is gone.
  sablier = {
    group = "resume"
  }
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Resume"
    "gethomepage.dev/description"  = "Online resume"
    "gethomepage.dev/icon"         = "mdi-file-account"
    "gethomepage.dev/group"        = "Finance & Personal"
    "gethomepage.dev/pod-selector" = ""
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
