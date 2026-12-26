variable "mysql_host" { type = string }
variable "postgresql_host" { type = string }

resource "kubernetes_config_map" "roundcubemail_config" {
  metadata {
    name      = "roundcubemail.config"
    namespace = "mailserver"

    labels = {
      app = "roundcubemail"
    }
    annotations = {
      "reloader.stakater.com/match" = "true"
    }
  }

  data = {
    # Disable TLS peer verification for internal service name connections
    # The mailserver cert is issued for mail.viktorbarzin.me, not the k8s service name
    "custom.php" = <<-EOF
    <?php
      $config['imap_conn_options'] = [
        'ssl' => [
          'verify_peer' => false,
          'verify_peer_name' => false,
        ],
      ];
      $config['smtp_conn_options'] = [
        'ssl' => [
          'verify_peer' => false,
          'verify_peer_name' => false,
        ],
      ];
    ?>
    EOF
  }
}


# des_key encrypts the IMAP password in each session and the persistent_login
# remember-me tokens (persistent_login.php:351,373). The docker entrypoint
# otherwise generates one into config/config.inc.php under /var/www/html; this
# Secret makes it declarative and survives a rebuilt tree (roundcubemail-docker
# entrypoint, ROUNDCUBEMAIL_DES_KEY wins over the generated one). A generated
# secret in Vault that no state holds (ADR-0046); raising wo_version rotates
# it and logs everyone out once.
module "roundcube_des_key" {
  source     = "../../../../modules/vault/generated_secret"
  path       = "generated/mailserver/roundcube-des-key"
  keys       = { des_key = { length = 24 } }
  wo_version = 1
  external_secret = {
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    name      = "roundcube-des-key"
  }
}

# The database password, from Vault secret/platform.
resource "kubernetes_manifest" "roundcube_db" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "roundcubemail-db"
      namespace = kubernetes_namespace.mailserver.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name           = "roundcubemail-db"
        creationPolicy = "Owner"
      }
      data = [
        { secretKey = "password", remoteRef = { key = "platform", property = "mailserver_roundcubemail_db_password" } },
      ]
    }
  }
}

# The Postgres password, from the Vault static role pg-roundcubemail (weekly,
# Tuesday 10:22). Reloader restarts Roundcube when it changes, because the
# entrypoint writes the password into config.docker.inc.php only at start.
resource "kubernetes_manifest" "roundcube_pg_db" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "roundcubemail-pg-db"
      namespace = kubernetes_namespace.mailserver.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { name = "vault-database", kind = "ClusterSecretStore" }
      target = {
        name = "roundcubemail-pg-db"
        template = {
          metadata = { annotations = { "reloader.stakater.com/match" = "true" } }
          data     = { password = "{{ .password }}" }
        }
      }
      data = [{ secretKey = "password", remoteRef = { key = "static-creds/pg-roundcubemail", property = "password" } }]
    }
  }
}

# /var/www/html stays on a volume. Tried emptyDir on 2026-11-09 and rolled
# back the same hour: on a fresh tree the entrypoint runs composer before it
# writes config/config.inc.php, so rcguard's database init fails, composer
# stops, and persistent_login is left as an empty directory (PHP error on every
# request, remember-me broken). With the tree kept, later starts take the
# installto.sh + composer install path, which works. volume_name re-binds the
# original PV (Retain) that holds the installed tree.
resource "kubernetes_persistent_volume_claim" "roundcube_html_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "roundcubemail-html-encrypted"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    volume_name        = "pvc-d0626f0b-ec2d-4ed9-b3fe-848891792c4f"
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

resource "kubernetes_persistent_volume_claim" "roundcube_enigma_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "roundcubemail-enigma-encrypted"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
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

# PHP2Shell (CVE-2026-109618, CVE-2026-109619) interim mitigation, 2026-10-21.
# Turns off the exploit paths the PHP advisory confirmed. It is not the
# fix: that is an image on PHP 8.5.12 / 8.4.27 / 8.3.36 / 8.2.35 or later, and
# this ConfigMap can go once the pinned image ships one.
resource "kubernetes_config_map" "php2shell_mitigation" {
  metadata {
    name      = "php2shell-mitigation"
    namespace = "mailserver"
  }
  data = {
    "zz-php2shell.ini" = <<-EOT
      session.upload_progress.enabled = 0
    EOT
  }
}

resource "kubernetes_deployment" "roundcubemail" {
  metadata {
    name      = "roundcubemail"
    namespace = "mailserver"
    labels = {
      "app" = "roundcubemail"
      tier  = var.tier
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = "1"
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        "app" = "roundcubemail"
      }
    }
    template {
      metadata {
        labels = {
          "app" = "roundcubemail"
        }
      }
      spec {
        container {
          name  = "roundcube"
          image = "roundcube/roundcubemail:1.7.7-apache"
          volume_mount {
            name       = "php2shell-mitigation"
            mount_path = "/usr/local/etc/php/conf.d/zz-php2shell.ini"
            sub_path   = "zz-php2shell.ini"
            read_only  = true
          }
          volume_mount {
            name       = "roundcube-config"
            mount_path = "/var/roundcube/config/custom.php"
            sub_path   = "custom.php"
          }
          env {
            name  = "ROUNDCUBEMAIL_DEFAULT_HOST"
            value = "ssl://mailserver" # internal k8s service name
          }
          env {
            name  = "ROUNDCUBEMAIL_DEFAULT_PORT"
            value = "993"
          }
          env {
            name  = "ROUNDCUBEMAIL_SMTP_SERVER"
            value = "tls://mailserver" # internal k8s service name
          }

          env {
            name  = "ROUNDCUBEMAIL_SMTP_PORT"
            value = 587
          }

          # DB Settings. On the shared Postgres since 2026-12-26 (MySQL until
          # then; docs/plans/2026-12-26-mysql-to-postgres-plan.md). The
          # entrypoint defaults the name to roundcubemail and the port to 5432.
          env {
            name  = "ROUNDCUBEMAIL_DB_TYPE"
            value = "pgsql"
          }
          env {
            name  = "ROUNDCUBEMAIL_DB_HOST"
            value = var.postgresql_host
          }
          env {
            name  = "ROUNDCUBEMAIL_DB_USER"
            value = "roundcubemail"
          }
          env {
            name = "ROUNDCUBEMAIL_DB_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.roundcube_pg_db.manifest.spec.target.name
                key  = "password"
              }
            }
          }
          # Plugins
          env {
            name = "ROUNDCUBEMAIL_DES_KEY"
            value_from {
              secret_key_ref {
                name = module.roundcube_des_key.secret_name
                key  = "des_key"
              }
            }
          }
          env {
            name  = "ROUNDCUBEMAIL_COMPOSER_PLUGINS"
            value = "mmvi/twofactor_webauthn,texxasrulez/persistent_login,dsoares/rcguard"
          }
          env {
            name  = "ROUNDCUBEMAIL_PLUGINS"
            value = "attachment_reminder,database_attachments,enigma,twofactor_webauthn,persistent_login,rcguard"
          }

          env {
            name  = "ROUNDCUBEMAIL_SMTP_DEBUG"
            value = "false"
          }
          env {
            name  = "ROUNDCUBEMAIL_DEBUG_LEVEL"
            value = "1"
          }
          env {
            name = "ROUNDCUBEMAIL_LOG_DRIVER"
            # value = "file"
            value = "syslog"
          }
          port {
            name           = "web"
            container_port = 80
            protocol       = "TCP"
          }
          volume_mount {
            name       = "html"
            mount_path = "/var/www/html"
          }
          volume_mount {
            name       = "enigma"
            mount_path = "/var/roundcube/enigma"
          }
          resources {
            requests = {
              cpu    = "25m"
              memory = "192Mi"
            }
            limits = {
              memory = "192Mi"
            }
          }
        }

        volume {
          name = "php2shell-mitigation"
          config_map {
            name = kubernetes_config_map.php2shell_mitigation.metadata[0].name
          }
        }
        volume {
          name = "roundcube-config"
          config_map {
            name = kubernetes_config_map.roundcubemail_config.metadata[0].name
          }
        }

        volume {
          name = "html"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.roundcube_html_encrypted.metadata[0].name
          }
        }
        volume {
          name = "enigma"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.roundcube_enigma_encrypted.metadata[0].name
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
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "roundcubemail" {
  metadata {
    name      = "roundcubemail"
    namespace = "mailserver"

    labels = {
      app = "roundcubemail"
    }
  }

  spec {
    selector = {
      app = "roundcubemail"
    }

    port {
      name     = "roundcube"
      protocol = "TCP"
      port     = 80
    }
  }
}

module "ingress" {
  source          = "../../../../modules/kubernetes/ingress_factory"
  dns_type        = "non-proxied"
  namespace       = "mailserver"
  name            = "mail"
  service_name    = "roundcubemail"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Roundcube Mail"
    "gethomepage.dev/description"  = "Webmail client"
    "gethomepage.dev/icon"         = "roundcube.png"
    "gethomepage.dev/group"        = "Productivity"
    "gethomepage.dev/pod-selector" = ""
  }
}
