# ha-fleet-backups: the HA fleet's backup store (docs/architecture/ha-fleet.md,
# "Backups"). Every Box's Home Assistant sends its nightly backup here with
# its webdav backup agent; a Reset sends a pre-Reset backup; Boxes read the
# golden backup here; the fleet manager worker reads sizes and prunes.
#
#   Box (HA webdav) --/sites/--+                  +--> ha-fleet-backups/sites/<slug>/
#   Box (ha-bootstrap) /golden/+--> Traefik ----> | 3 rclone serve webdav -> Garage bucket
#   worker, golden save /all/--+   (DNS-only)     +--> ha-fleet-backups/golden/, everything
#
# One Garage app bucket, ha-fleet-backups, 10 GiB for all Sites together
# (stacks/garage local.app_buckets). In front of it one pod runs three
# rclone WebDAV servers, one per path, each with --auth-proxy fleet_auth.py:
#
#   path       login              reaches
#   /sites/    site-<slug>-v<N>   sites/<slug>/, read and write
#   /golden/   any Site login     golden/, read only (--read-only)
#   /all/      admin              the whole bucket, read and write
#
# A Site's password is sha256("<master>:<slug>:<N>") in lowercase hex.
# stacks/ha-fleet computes the same value for each Site's Vault entries, so a
# new Site needs no step here. To replace one Site's login, raise its
# store_login_version in the site list, add "<slug>:<old N>" to
# local.revoked_logins, apply this stack and stacks/ha-fleet, then give the
# Site's Home Assistant the new login (by hand, or with a Reset).
#
# Limits a client must know:
#   - Traefik's websecure readTimeout is 3600 s, so one upload must end within
#     an hour: about 900 MB at the 2 Mbit/s uplink the fleet promises.
#   - A PUT under a folder that does not exist answers 409: MKCOL it first.
#   - A write past the quota answers 405.
#   - /sites/ and /golden/ keep the default rate limit: 10 requests a second
#     per client, bursts of 50. /all/ has none (see module.ingress_all).

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals {
  namespace = "ha-fleet-backups"
  host      = "ha-fleet-backups"
  labels    = { app = "ha-fleet-backups" }
  # The same literal pins as stacks/garage, so Renovate moves them together.
  rclone_image = "docker.io/rclone/rclone:1.76.0@sha256:7cbeec24a44f206067597c0368be4de90ae19a64d5113c7d1938bd737a81e466"
  python_image = "docker.io/library/python:3.15.3-alpine@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b"
  fronts = {
    sites  = 8080
    golden = 8081
    all    = 8082
  }
  # Memory limit of each front's container, in MiB; GOMEMLIMIT is 80% of it.
  # Every Site uploads its nightly backup at 02:00 site time, and an upload
  # over a Box's uplink takes 30 minutes or more, so they all overlap. Each
  # holds about 15 MiB in the sites front (fleet_auth.py keeps one 5 MiB part
  # in flight). In tests/ha-fleet-backups, 24 at once peaked at 348 MiB.
  front_memory_mib = { sites = 512, golden = 256, all = 256 }

  # Site logins the store refuses, as "<slug>:<N>". Empty until a login leaks.
  revoked_logins = []

  # Written to Vault once. NEVER raise it: that makes a new master, which
  # changes every Site's store password, and every provisioned Home Assistant
  # then needs its new login by hand or a Reset. The url is in the same
  # write, so changing it does the same.
  secrets_version = 1
}

locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "ha_fleet_backups" {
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

# ── Secrets ──

# Generated secrets that no state holds (ADR-0046). stacks/ha-fleet reads
# master to compute each Site's store password; the fleet manager worker and
# `homelab fleet` read url and admin_password.
ephemeral "random_password" "master" {
  length  = 64
  special = false
}

ephemeral "random_password" "admin" {
  length  = 32
  special = false
}

resource "vault_kv_secret_v2" "store" {
  mount = "secret"
  name  = "ha-fleet-backups"
  data_json_wo = jsonencode({
    url            = "https://${local.host}.viktorbarzin.me"
    master         = ephemeral.random_password.master.result
    admin_password = ephemeral.random_password.admin.result
  })
  data_json_wo_version = local.secrets_version
  disable_read         = true

  lifecycle {
    prevent_destroy = true
  }
}

# The store's own secrets and the bucket's S3 key (stacks/garage writes
# secret/garage-apps/ha-fleet-backups). The fleet_auth.py of each rclone
# process reads them from its env.
resource "kubernetes_manifest" "store_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ha-fleet-backups"
      namespace = kubernetes_namespace.ha_fleet_backups.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ha-fleet-backups"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = concat(
        [
          { secretKey = "MASTER", remoteRef = { key = vault_kv_secret_v2.store.name, property = "master" } },
          { secretKey = "ADMIN_PASSWORD", remoteRef = { key = vault_kv_secret_v2.store.name, property = "admin_password" } },
        ],
        [
          for name in ["S3_ENDPOINT", "S3_REGION", "S3_BUCKET", "S3_ACCESS_KEY_ID", "S3_SECRET_ACCESS_KEY"] : {
            secretKey = name
            remoteRef = { key = "garage-apps/ha-fleet-backups", property = name }
          }
        ],
      )
    }
  }
}

# ── The store ──

resource "kubernetes_config_map" "scripts" {
  metadata {
    name      = "ha-fleet-backups-scripts"
    namespace = kubernetes_namespace.ha_fleet_backups.metadata[0].name
  }
  data = {
    "fleet_auth.py" = file("${path.module}/files/fleet_auth.py")
    "serve.sh"      = file("${path.module}/files/serve.sh")
  }
}

resource "kubernetes_deployment" "store" {
  metadata {
    name      = "ha-fleet-backups"
    namespace = kubernetes_namespace.ha_fleet_backups.metadata[0].name
    labels    = local.labels
    annotations = {
      "secret.reloader.stakater.com/reload" = "ha-fleet-backups"
      # The ingress-readiness audit skips it (ingress_readiness_audit.py).
      "monitoring.viktorbarzin.me/no-http-readiness" = "rclone WebDAV fronts; every path needs a Basic login that fleet_auth.py checks, so readiness is TCP"
    }
  }

  spec {
    # One copy: nothing in the pod keeps state, and a Box retries a failed
    # backup the next night.
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.labels
    }
    template {
      metadata {
        labels = local.labels
        annotations = {
          "checksum/scripts" = sha256(jsonencode(kubernetes_config_map.scripts.data))
        }
      }
      spec {
        priority_class_name             = local.rg.class
        automount_service_account_token = false
        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
        }

        # The rclone image has no python, and fleet_auth.py needs one, so the
        # store runs in the python image with rclone's static binary copied
        # out of the pinned rclone image.
        init_container {
          name    = "rclone"
          image   = local.rclone_image
          command = ["/bin/sh", "-c", "cp /usr/local/bin/rclone /opt/rclone/"]
          volume_mount {
            name       = "rclone"
            mount_path = "/opt/rclone"
          }
          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "64Mi" }
          }
        }

        dynamic "container" {
          for_each = local.fronts
          content {
            name    = container.key
            image   = local.python_image
            command = ["/bin/sh", "/scripts/serve.sh", container.key, tostring(container.value)]
            env {
              name  = "HOME"
              value = "/tmp"
            }
            env {
              name  = "GOMEMLIMIT"
              value = "${floor(local.front_memory_mib[container.key] * 0.8)}MiB"
            }
            env {
              name  = "REVOKED_LOGINS"
              value = join(" ", local.revoked_logins)
            }
            env_from {
              secret_ref {
                name = "ha-fleet-backups"
              }
            }
            port {
              name           = container.key
              container_port = container.value
            }
            readiness_probe {
              tcp_socket {
                port = container.value
              }
              period_seconds = 10
            }
            liveness_probe {
              tcp_socket {
                port = container.value
              }
              initial_delay_seconds = 10
              period_seconds        = 30
            }
            volume_mount {
              name       = "rclone"
              mount_path = "/opt/rclone"
              read_only  = true
            }
            volume_mount {
              name       = "scripts"
              mount_path = "/scripts"
              read_only  = true
            }
            volume_mount {
              name       = "tmp"
              mount_path = "/tmp"
            }
            resources {
              requests = { cpu = "20m", memory = "64Mi" }
              limits   = { memory = "${local.front_memory_mib[container.key]}Mi" }
            }
          }
        }

        volume {
          name = "rclone"
          empty_dir {
            size_limit = "128Mi"
          }
        }
        volume {
          name = "scripts"
          config_map {
            name = kubernetes_config_map.scripts.metadata[0].name
          }
        }
        volume {
          name = "tmp"
          empty_dir {
            size_limit = "256Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      metadata[0].labels["tier"],                                                              # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }

  depends_on = [kubernetes_manifest.store_secrets]
}

resource "kubernetes_service" "store" {
  metadata {
    name      = "ha-fleet-backups"
    namespace = kubernetes_namespace.ha_fleet_backups.metadata[0].name
    labels    = local.labels
  }
  spec {
    selector = local.labels
    dynamic "port" {
      for_each = local.fronts
      content {
        name        = port.key
        port        = port.value
        target_port = port.value
      }
    }
  }
}

# ── Ingress ──
#
# DNS-only, as Forgejo: a backup is one PUT of up to about 900 MB, and
# Cloudflare's proxy refuses a request body over 100 MB. No max_body_size:
# it would add a Buffering middleware that holds the whole body.
# No external Uptime Kuma monitor: / has no route, and every path answers 401
# without a login. HAFleetBackupStatusStale fires when the worker cannot read
# the store.

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": WebDAV for Home Assistant's webdav backup agent; fleet_auth.py checks each Basic login.
  auth             = "none"
  dns_type         = "non-proxied"
  namespace        = kubernetes_namespace.ha_fleet_backups.metadata[0].name
  name             = "ha-fleet-backups"
  host             = local.host
  ingress_path     = ["/sites/"]
  service_name     = kubernetes_service.store.metadata[0].name
  port             = local.fronts.sites
  tls_secret_name  = var.tls_secret_name
  turnstile        = false # machine-only WebDAV API: no browser solves a challenge
  anti_ai_scraping = false # machine-only WebDAV API behind a login
  extra_annotations = {
    "gethomepage.dev/description" = "WebDAV backup store of the HA fleet: each Site's nightly Home Assistant backups and the golden backup"
    "gethomepage.dev/icon"        = "mdi-backup-restore"
    "gethomepage.dev/group"       = "Smart Home"
  }
}

module "ingress_golden" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": WebDAV read by Boxes during provisioning; fleet_auth.py checks each Basic login.
  auth             = "none"
  dns_type         = "none" # module.ingress owns the record
  namespace        = kubernetes_namespace.ha_fleet_backups.metadata[0].name
  name             = "ha-fleet-backups-golden"
  full_host        = "${local.host}.viktorbarzin.me"
  ingress_path     = ["/golden/"]
  service_name     = kubernetes_service.store.metadata[0].name
  port             = local.fronts.golden
  tls_secret_name  = var.tls_secret_name
  turnstile        = false # machine-only WebDAV API
  anti_ai_scraping = false # machine-only WebDAV API behind a login
  homepage_enabled = false
}

module "ingress_all" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": WebDAV for the fleet manager worker and `homelab fleet golden save`; fleet_auth.py admits only the admin login.
  auth             = "none"
  dns_type         = "none" # module.ingress owns the record
  namespace        = kubernetes_namespace.ha_fleet_backups.metadata[0].name
  name             = "ha-fleet-backups-all"
  full_host        = "${local.host}.viktorbarzin.me"
  ingress_path     = ["/all/"]
  service_name     = kubernetes_service.store.metadata[0].name
  port             = local.fronts.all
  tls_secret_name  = var.tls_secret_name
  turnstile        = false # machine-only WebDAV API
  anti_ai_scraping = false # machine-only WebDAV API behind a login
  homepage_enabled = false
  # The worker's store read sends about 9 requests per Site in a row from one
  # pod IP, past the default burst of 50 at 6 to 8 Sites. Only the admin
  # login opens /all/, and its 32-character password needs no rate limit.
  skip_default_rate_limit = true
}
