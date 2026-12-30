variable "tls_secret_name" {}
variable "tier" { type = string }
# ADR-0066: the restart group of this module's namespace and pods, one entry of
# local.restart_groups from the stack root (terragrunt.hcl generates it).
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}
variable "mail_host" { type = string }
variable "nfs_server" { type = string }

resource "kubernetes_namespace" "vaultwarden" {
  metadata {
    name = "vaultwarden"
    labels = merge({
      "istio-injection" : "disabled"
      tier = var.tier
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# SMTP password from Vault secret/platform vaultwarden_smtp_password. ESO
# copies it into the Secret vaultwarden-secrets, so no state holds the value
# (ADR-0046).
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "vaultwarden-secrets"
      namespace = kubernetes_namespace.vaultwarden.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "vaultwarden-secrets"
      }
      data = [{
        secretKey = "smtp_password"
        remoteRef = { key = "platform", property = "vaultwarden_smtp_password" }
      }]
    }
  }
}

resource "kubernetes_persistent_volume_claim" "vaultwarden_data_encrypted" {
  metadata {
    name      = "vaultwarden-data-encrypted"
    namespace = kubernetes_namespace.vaultwarden.metadata[0].name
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

resource "kubernetes_deployment" "vaultwarden" {
  metadata {
    name      = "vaultwarden"
    namespace = kubernetes_namespace.vaultwarden.metadata[0].name
    labels = {
      app  = "vaultwarden"
      tier = var.tier
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "vaultwarden"
      }
    }
    template {
      metadata {
        labels = {
          "app" = "vaultwarden"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        image_pull_secrets {
          name = module.loop.image_pull_secret
        }
        init_container {
          name  = module.loop.init.name
          image = module.loop.init.image
          args  = module.loop.init.args
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
          }
        }
        container {
          image = "vaultwarden/server:1.38.0"
          name  = "vaultwarden"

          resources {
            # Request 512Mi -> 256Mi on 2026-11-02, after the k8s upgrade drain could not place evicted pods: 30-day peak working set 196Mi.
            # Limit unchanged.
            requests = {
              cpu    = "10m"
              memory = "256Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }

          env {
            name  = "DOMAIN"
            value = "https://vaultwarden.viktorbarzin.me"
          }
          # env {
          #   name  = "ADMIN_TOKEN"
          #   value = ""
          # }
          env {
            name  = "SMTP_HOST"
            value = var.mail_host
          }
          env {
            name  = "SMTP_FROM"
            value = "vaultwarden@viktorbarzin.me"
          }
          env {
            name  = "SMTP_PORT"
            value = "587"
          }
          env {
            name  = "SMTP_SECURITY"
            value = "starttls"
          }
          env {
            name  = "SMTP_USERNAME"
            value = "vaultwarden@viktorbarzin.me"
          }
          env {
            name = "SMTP_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret.manifest.spec.target.name
                key  = "smtp_password"
              }
            }
          }

          port {
            container_port = 80
          }
          liveness_probe {
            http_get {
              path = "/alive"
              port = 80
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/alive"
              port = 80
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
        }
        # The backup Loop (bottom of this file). job-runtime has sqlite3 and curl.
        container {
          name    = module.loop.container_name
          image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
          command = module.loop.command
          port {
            name           = module.loop.port.name
            container_port = module.loop.port.number
          }
          # Backup peak working set 2.6Mi, integrity check 4.9Mi (7 days to
          # 2026-12-30), plus 16Mi for supercronic.
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
            read_only  = true
          }
          volume_mount {
            name       = "backup"
            mount_path = "/backup"
          }
          volume_mount {
            name       = "backup-script"
            mount_path = "/scripts"
            read_only  = true
          }
        }
        volume {
          name = module.loop.volume
          empty_dir {}
        }
        volume {
          name = "backup"
          persistent_volume_claim {
            claim_name = module.nfs_vaultwarden_backup_host.claim_name
          }
        }
        volume {
          name = "backup-script"
          config_map {
            name = kubernetes_config_map.vaultwarden_backup_script.metadata[0].name
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.vaultwarden_data_encrypted.metadata[0].name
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
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      metadata[0].annotations["kubernetes.io/change-cause"],                                   # rollout tooling rewrites this
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "vaultwarden" {
  metadata {
    name      = "vaultwarden"
    namespace = kubernetes_namespace.vaultwarden.metadata[0].name
    labels = {
      "app" = "vaultwarden"
    }
  }

  spec {
    selector = {
      app = "vaultwarden"
    }
    port {
      name     = "http"
      port     = "80"
      protocol = "TCP"
    }
  }
}

module "ingress" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # Bitwarden-compatible API — mobile app, browser extension, desktop app, and
  # CLI all hit /api, /identity, /events with Bitwarden master-password / token
  # auth. Forward-auth would block every native client. Vaultwarden's own auth
  # is the gate.
  # auth = "app": Bitwarden-compatible API — mobile app, browser extension, desktop app use token auth against Vaultwarden's own auth; backend is the gate.
  auth      = "app"
  dns_type  = "proxied"
  namespace = kubernetes_namespace.vaultwarden.metadata[0].name
  name      = "vaultwarden"
  # No Turnstile gate: Bitwarden apps open its SSO/WebAuthn connector pages in a webview (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile       = false
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Vaultwarden"
    "gethomepage.dev/description"  = "Password manager"
    "gethomepage.dev/icon"         = "vaultwarden.png"
    "gethomepage.dev/group"        = "Identity & Security"
    "gethomepage.dev/pod-selector" = ""
  }
}

# -----------------------------------------------------------------------------
# Backup — a Loop in the vaultwarden pod (ADR-0069, docs/agents/loops.md).
# Every 6h: sqlite .backup plus data files to NFS, then PRAGMA integrity_check
# on the fresh copy. It pushes backup_* to job vaultwarden-backup and the
# integrity result to job vaultwarden-integrity (VaultwardenSQLiteCorrupt).
# The maintenance window's Twin leaves the Loop out (twin.no-loop), so the NFS
# volume keeps vaultwarden movable.
# -----------------------------------------------------------------------------

module "nfs_vaultwarden_backup_host" {
  source             = "../../../../modules/kubernetes/nfs_volume"
  name               = "vaultwarden-backup-host"
  namespace          = kubernetes_namespace.vaultwarden.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/vaultwarden-backup"
  storage_class_name = "nfs-pve"
}

# Read again at each run (no subPath), so a script change needs no restart.
resource "kubernetes_config_map" "vaultwarden_backup_script" {
  metadata {
    name      = "vaultwarden-backup-script"
    namespace = kubernetes_namespace.vaultwarden.metadata[0].name
  }
  data = {
    "backup.sh" = <<-EOT
      #!/bin/sh
      set -euxo pipefail
      PUSHGW="http://prometheus-prometheus-pushgateway.monitoring.svc.cluster.local:9091"
      _t0=$(date +%s)
      _rb0=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
      _wb0=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)

      now=$(date +"%Y_%m_%d_%H_%M")
      mkdir -p /backup/$now
      # Safe SQLite backup (handles WAL/locks)
      sqlite3 /data/db.sqlite3 ".backup /backup/$now/db.sqlite3"
      # Integrity check on the fresh copy, not the live database
      result=$(sqlite3 /backup/$now/db.sqlite3 "PRAGMA integrity_check;" 2>&1) || true
      if [ "$result" != "ok" ]; then
        echo "ERROR: backup copy failed integrity check, removing: $result"
        rm -rf /backup/$now
        printf 'vaultwarden_sqlite_integrity_ok 0\nvaultwarden_sqlite_integrity_check_timestamp %s\n' "$(date +%s)" |
          curl -s --data-binary @- "$PUSHGW/metrics/job/vaultwarden-integrity/instance/vaultwarden"
        exit 1
      fi
      printf 'vaultwarden_sqlite_integrity_ok 1\nvaultwarden_sqlite_integrity_check_timestamp %s\n' "$(date +%s)" |
        curl -s --data-binary @- "$PUSHGW/metrics/job/vaultwarden-integrity/instance/vaultwarden"
      # Copy RSA keys, attachments, sends, config
      cp -a /data/rsa_key.pem /data/rsa_key.pub.pem /backup/$now/ 2>/dev/null || true
      cp -a /data/attachments /backup/$now/ 2>/dev/null || true
      cp -a /data/sends /backup/$now/ 2>/dev/null || true
      cp -a /data/config.json /backup/$now/ 2>/dev/null || true
      # Rotate — 30 day retention
      find /backup -maxdepth 1 -mindepth 1 -type d -mtime +30 -exec rm -rf {} +

      _dur=$(($(date +%s) - _t0))
      _rb1=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
      _wb1=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
      echo "=== Backup IO Stats ==="
      echo "duration: $${_dur}s"
      echo "read:    $(( (_rb1 - _rb0) / 1048576 )) MiB"
      echo "written: $(( (_wb1 - _wb0) / 1048576 )) MiB"
      echo "output:  $(du -sh /backup/$now | awk '{print $1}')"

      _out_bytes=$(du -sb /backup/$now | awk '{print $1}')
      printf 'backup_duration_seconds %s\nbackup_read_bytes %s\nbackup_written_bytes %s\nbackup_output_bytes %s\nbackup_last_success_timestamp %s\n' \
        "$_dur" "$((_rb1 - _rb0))" "$((_wb1 - _wb0))" "$_out_bytes" "$(date +%s)" |
        curl -s --data-binary @- "$PUSHGW/metrics/job/vaultwarden-backup"
    EOT
  }
}

module "loop" {
  source = "../../../../modules/kubernetes/loop"
  tasks = {
    backup = {
      schedule = "0 */6 * * *"
      command  = "sh /scripts/backup.sh"
    }
  }
}
