variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "postgresql_host" { type = string }

## Setup
## Need to manually add
## user: shlink
## password: var.url_shortener_mysql_password
## to the mysql tier

variable "domain" {
  default = "url.viktorbarzin.me"
}

resource "kubernetes_namespace" "shlink" {
  metadata {
    name = "url"
    labels = {
      "istio-injection" : "disabled"
      tier            = local.tiers.aux
      "restart-group" = "3-user-facing"
    }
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
      name      = "url-secrets"
      namespace = "url"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "url-secrets"
      }
      dataFrom = [{
        extract = {
          key = "url"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.shlink]
}

# DB credentials from Vault database engine (rotated every 24h). The shlink
# pod reads them with env_from.
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "url-db-creds"
      namespace = "url"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "url-db-creds"
        template = {
          data = {
            DB_USER     = "shlink"
            DB_PASSWORD = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/mysql-shlink"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.shlink]
}

# Postgres login (Vault static role pg-shlink, rotated Tuesdays 10:24), read
# by the shlink pod with env_from. docs/plans/2026-12-26-mysql-to-postgres-plan.md
resource "kubernetes_manifest" "pg_db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "url-pg-db-creds"
      namespace = kubernetes_namespace.shlink.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { name = "vault-database", kind = "ClusterSecretStore" }
      target = {
        name = "url-pg-db-creds"
        template = {
          metadata = { annotations = { "reloader.stakater.com/match" = "true" } }
          data = {
            DB_USER     = "shlink"
            DB_PASSWORD = "{{ .password }}"
          }
        }
      }
      data = [{ secretKey = "password", remoteRef = { key = "static-creds/pg-shlink", property = "password" } }]
    }
  }
}

# mysql-config: the KV copy of the shlink MySQL login. The pod reads
# url-db-creds (the rotated one) instead; this Secret is kept for anything
# outside this stack that still reads it. ESO fills it from secret/url, so the
# stack holds no password (ADR-0046).
resource "kubernetes_manifest" "mysql_config_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "mysql-config"
      namespace = "url"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "mysql-config"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            DB_USER     = "shlink"
            DB_PASSWORD = "{{ .db_password }}"
          }
        }
      }
      data = [{
        secretKey = "db_password"
        remoteRef = {
          key      = "url"
          property = "db_password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.shlink]
}

# Adopted by the ExternalSecret above on 2026-12-07 with the same data hash.
removed {
  from = kubernetes_secret.mysql_config
  lifecycle {
    destroy = false
  }
}

# this depends on the mysql installation
# resource "kubectl_manifest" "mysql-user" {
#   yaml_body = <<-YAML
#     apiVersion: mysql.presslabs.org/v1alpha1
#     kind: MysqlUser
#     metadata:
#       name: shlink
#      namespace = kubernetes_namespace.shlink.metadata[0].name
#     spec:
#       user: shlink
#       clusterRef:
#         name: mysql-cluster
#        namespace = kubernetes_namespace.shlink.metadata[0].name
#       password:
#         name: mysql-config
#         key: password
#       allowedHosts:
#         - '%'
#   YAML
#   # permissions:
#   #   - schema: db-name-in-mysql
#   #     tables: ["table1", "table2"]
#   #     permissions:
#   #       - SELECT
#   #       - UPDATE
#   #       - CREATE
#   # allowedHosts:
#   #   - localhost
# }

# PHP2Shell (CVE-2026-109618, CVE-2026-109619) interim mitigation, 2026-10-21.
# Turns off the exploit paths the PHP advisory confirmed (fatal_error_backtraces
# exists on PHP 8.5 only). It is not the fix: that is an image on PHP 8.5.12 /
# 8.4.27 / 8.3.36 / 8.2.35 or later, and this ConfigMap can go once the pinned
# image ships one.
resource "kubernetes_config_map" "php2shell_mitigation" {
  metadata {
    name      = "php2shell-mitigation"
    namespace = kubernetes_namespace.shlink.metadata[0].name
  }
  data = {
    "zz-php2shell.ini" = <<-EOT
      session.upload_progress.enabled = 0
      fatal_error_backtraces = 0
    EOT
  }
}

resource "kubernetes_deployment" "shlink" {
  metadata {
    name      = "shlink"
    namespace = kubernetes_namespace.shlink.metadata[0].name
    labels = {
      run  = "shlink"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        run = "shlink"
      }
    }
    template {
      metadata {
        labels = {
          run = "shlink"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "pg-cluster-rw.dbaas:5432"
        }
      }
      spec {
        container {
          image = "shlinkio/shlink:5.2.1"
          volume_mount {
            name       = "php2shell-mitigation"
            mount_path = "/usr/local/etc/php/conf.d/zz-php2shell.ini"
            sub_path   = "zz-php2shell.ini"
            read_only  = true
          }
          name = "shlink"
          env {
            name  = "DEFAULT_DOMAIN"
            value = var.domain
          }
          env {
            name  = "SHORT_DOMAIN_SCHEMA"
            value = "https"
          }
          env {
            name = "GEOLITE_LICENSE_KEY"
            value_from {
              secret_key_ref {
                name = "url-secrets"
                key  = "geolite_license_key"
              }
            }
          }
          # RoadRunner worker pools. The image's .rr.yml defaults both to 0,
          # which means one PHP worker per node CPU in EACH pool: 32 workers
          # (~35 MB each) on 16-CPU k8s-node1, which blows the 704Mi limit at
          # startup (KernelOOMKiller php/rr, 2026-12-18). On 8-CPU nodes the 16
          # workers peaked at 440-640 MiB. Peak traffic over 14 days was
          # 0.05 req/s, so a small fixed pool is plenty and node-independent.
          env {
            name  = "WEB_WORKER_NUM"
            value = "4"
          }
          env {
            name  = "TASK_WORKER_NUM"
            value = "2"
          }
          # DB config. On the shared Postgres since 2026-12-26 (MySQL until
          # then; docs/plans/2026-12-26-mysql-to-postgres-plan.md). The postgres
          # driver defaults the port to 5432 and the database name to shlink.
          env {
            name  = "DB_DRIVER"
            value = "postgres"
          }
          env {
            name  = "DB_HOST"
            value = var.postgresql_host
          }
          # env {
          #   name  = "DB_USER"
          #   value = "shlink"
          # }
          env_from {
            secret_ref {
              name = kubernetes_manifest.pg_db_external_secret.manifest.spec.target.name
            }
          }
          # env {
          #   name  = "DB_PASSWORD"
          #   value = data.vault_kv_secret_v2.secrets.data["db_password"]
          # }
          resources {
            limits = {
              memory = "704Mi"
            }
            requests = {
              cpu    = "25m"
              memory = "512Mi"
            }
          }
          port {
            container_port = 8080
          }
          liveness_probe {
            http_get {
              path = "/rest/v3/health"
              port = 8080
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/rest/v3/health"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
        }
        volume {
          name = "php2shell-mitigation"
          config_map {
            name = kubernetes_config_map.php2shell_mitigation.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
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
}

resource "kubernetes_service" "shlink" {
  metadata {
    name      = "shlink"
    namespace = kubernetes_namespace.shlink.metadata[0].name
    labels = {
      "run" = "shlink"
    }
  }

  spec {
    selector = {
      run = "shlink"
    }
    port {
      name        = "http"
      port        = "80"
      target_port = "8080"
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": url.viktorbarzin.me serves public short-link redirects plus
  # the shlink REST API, which is self-gated by its X-Api-Key (CrowdSec +
  # rate-limit + anti-AI bot-block still front it). Authentik forward-auth must
  # NOT gate it — forward-auth 302s shlink-web's cross-origin API XHR (CORS
  # preflight) and SSO-bounces every public short link. The admin web UI
  # (shlink.viktorbarzin.me) stays auth = "required" via module.ingress-web.
  auth            = "none"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.shlink.metadata[0].name
  name            = "url"
  service_name    = "shlink"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Shlink"
    "gethomepage.dev/description"  = "URL shortener"
    "gethomepage.dev/icon"         = "shlink.png"
    "gethomepage.dev/group"        = "Productivity"
    "gethomepage.dev/pod-selector" = ""
    "gethomepage.dev/widget.type"  = "shlink"
    "gethomepage.dev/widget.url"   = "http://shlink.shlink.svc.cluster.local:8080"
    # A placeholder that Homepage fills from its HOMEPAGE_VAR_* env (ExternalSecret
    # homepage-widget-secrets in stacks/homepage), so no state holds the key.
    "gethomepage.dev/widget.key" = "{{HOMEPAGE_VAR_SHLINK_KEY}}"
  }
}


# Shlink web client

# servers.json for the web client: it carries the shlink API key, so it is a
# Secret that ESO renders from secret/url, not a ConfigMap (ADR-0046).
resource "kubernetes_manifest" "shlink_web_servers" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "shlink-web-servers"
      namespace = "url"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "shlink-web-servers"
        template = {
          engineVersion = "v2"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            "servers.json" = "[{\"apiKey\":{{ .api_key | toJson }},\"name\":\"Main\",\"url\":\"https://url.viktorbarzin.me\"}]"
          }
        }
      }
      data = [{
        secretKey = "api_key"
        remoteRef = {
          key      = "url"
          property = "api_key"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.shlink]
}

resource "kubernetes_deployment" "shlink-web" {
  metadata {
    name      = "shlink-web"
    namespace = kubernetes_namespace.shlink.metadata[0].name
    labels = {
      run  = "shlink-web"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        run = "shlink-web"
      }
    }
    template {
      metadata {
        labels = {
          run = "shlink-web"
        }
      }
      spec {
        container {
          image = "shlinkio/shlink-web-client:4.9.1"
          name  = "shlink-web"
          volume_mount {
            mount_path = "/usr/share/nginx/html/servers.json"
            sub_path   = "servers.json"
            name       = "config"
          }
          resources {
            limits = {
              memory = "64Mi"
            }
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
          }
          # shlinkio/shlink-web-client 4.x serves via non-root nginx on port 8080.
          # The ancient 0.1.1 image served on 80; Keel's 2026-05-26 match-tag
          # rewrite had pinned the untagged (:latest) image down to 0.1.1, which
          # forced this whole block to 80 and broke the admin UI (the 0.1.1 client
          # also speaks the removed /rest/v1/authenticate API). Pinned to 4.7.1 —
          # keep container port + probes + service target_port at 8080.
          port {
            container_port = 8080
          }
          liveness_probe {
            http_get {
              path = "/"
              port = 8080
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
        }
        volume {
          name = "config"
          secret {
            secret_name = "shlink-web-servers"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "shlink-web" {
  metadata {
    name      = "shlink-web"
    namespace = kubernetes_namespace.shlink.metadata[0].name
    labels = {
      "run" = "shlink-web"
    }
  }

  spec {
    selector = {
      run = "shlink-web"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8080
    }
  }
}

module "ingress-web" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.shlink.metadata[0].name
  name            = "shlink"
  service_name    = "shlink-web"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  extra_annotations = {
    "gethomepage.dev/enabled"      = "false"
    "gethomepage.dev/name"         = "Shlink Web"
    "gethomepage.dev/description"  = "URL shortener web client"
    "gethomepage.dev/icon"         = "shlink.png"
    "gethomepage.dev/group"        = "Productivity"
    "gethomepage.dev/pod-selector" = ""
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z
