variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "redis_host" { type = string }
variable "postgresql_host" { type = string }

# Nextcloud image tag, read by Renovate (docker.io/library/nextcloud). Majors
# step one at a time (32 -> 33 -> 34 -> 35): the image entrypoint refuses to
# skip a major. Majors are held in renovate.json5 and applied by hand. Before
# each hop: maintenance mode on, a pg_dump -Fc of the nextcloud DB, and a thin
# LVM snapshot of the data PVC (`lvcreate -s` on the Proxmox host, named
# <lv>_snap_<YYYYMMDD_HHMM> so the nightly prune removes them). The entrypoint
# runs occ upgrade and keeps the maintenance flag, also when files/upgrade-hook.sh
# has to finish a hop that stopped; after the last hop: maintenance off,
# occ app:update --all, and compare the enabled apps with the dump (32 -> 35 on
# 2026-10-12 took four minutes per hop, and the whiteboard app had to be
# reinstalled). Maintenance mode answers 503 to every request, so after 10
# minutes of it HighServiceErrorRate and IngressErrorRate5xxHigh fire for
# nextcloud; during a supervised window that is expected.
# Never set this below the version in the DB; Nextcloud refuses a downgrade.
variable "nextcloud_image_tag" {
  type = string
  # renovate: datasource=docker depName=docker.io/library/nextcloud
  default = "35.0.3"
}


resource "kubernetes_namespace" "nextcloud" {
  metadata {
    name = "nextcloud"
    labels = {
      "istio-injection" : "disabled"
      tier                                    = local.tiers.edge
      "resource-governance/custom-limitrange" = "true"
      "resource-governance/custom-quota"      = "true"
      "restart-group"                         = "2-user-facing"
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
      name      = "nextcloud-secrets"
      namespace = "nextcloud"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "nextcloud-secrets"
      }
      dataFrom = [{
        extract = {
          key = "nextcloud"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.nextcloud]
}

# The shared Redis ACL user nextcloud: only this namespace's own key of Vault
# secret/redis/users (docs/runbooks/redis-acl.md). chart_values.yaml passes it
# as NC_REDIS_PASSWORD to zzz-redis.config.php.
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "nextcloud-redis"
      namespace = "nextcloud"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "nextcloud-redis"
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "nextcloud"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.nextcloud]
}

# DB credentials from Vault database engine (rotated every 24h)
# Nextcloud Helm chart reads password at runtime via existingSecret reference
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "nextcloud-db-creds"
      namespace = "nextcloud"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "nextcloud-db-creds"
        template = {
          data = {
            DB_PASSWORD = "{{ .password }}"
            db-username = "nextcloud"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-nextcloud"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.nextcloud]
}

resource "kubernetes_resource_quota" "nextcloud" {
  metadata {
    name      = "nextcloud-quota"
    namespace = kubernetes_namespace.nextcloud.metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"    = "4"
      "requests.memory" = "8Gi"
      "limits.memory"   = "16Gi"
      pods              = "10"
    }
  }
}

resource "kubernetes_limit_range" "nextcloud" {
  metadata {
    name      = "nextcloud-limits"
    namespace = kubernetes_namespace.nextcloud.metadata[0].name
  }
  spec {
    limit {
      type = "Container"
      default = {
        memory = "256Mi"
      }
      default_request = {
        cpu    = "25m"
        memory = "64Mi"
      }
      max = {
        memory = "8Gi"
      }
    }
  }
}

resource "helm_release" "nextcloud" {
  namespace = kubernetes_namespace.nextcloud.metadata[0].name
  name      = "nextcloud"

  repository = "https://nextcloud.github.io/helm/"
  chart      = "nextcloud"
  # Not atomic: the image entrypoint runs `occ upgrade` before Apache starts,
  # so a failed rollout has usually migrated the DB already. An atomic rollback
  # would put the previous image on that DB, and Nextcloud refuses to start on
  # a newer schema. A failed release stays on the new image to fix forward.
  atomic          = false
  cleanup_on_fail = false
  version         = "9.4.6"

  values = [
    templatefile("${path.module}/chart_values.yaml", {
      tls_secret_name    = var.tls_secret_name
      postgresql_host    = var.postgresql_host
      image_tag          = var.nextcloud_image_tag
      trusted_domains    = concat(["localhost", "nextcloud.viktorbarzin.me"], [for k in keys(local.office_hosts) : "${k}.viktorbarzin.me"])
      linked_uids        = join(" ", local.office_linked_uids)
      oidc_client_id     = local.oidc_client_id
      oidc_discovery_url = local.oidc_discovery_url
    }),
    # One script as three entrypoint hooks: an image upgrade that stops halfway
    # (probe kill, rollout, node drain, failed migration) is finished on the
    # next container start, and the maintenance flag goes back to what it was
    # before the upgrade. Why and how: the header of files/upgrade-hook.sh.
    # The chart mounts one script per hook, so before-starting is the upgrade
    # hook followed by office-hooks.sh (the office hosts' Nextcloud settings),
    # which needs an upgrade that has finished. The entrypoint runs it as
    # www-data on every start, before Apache; a non-zero exit stops the
    # container. A change to either file restarts the pod (the chart's
    # hooks-hash annotation).
    yamlencode({ nextcloud = { hooks = merge(
      { for hook in ["pre-upgrade", "post-upgrade"] : hook => file("${path.module}/files/upgrade-hook.sh") },
      { "before-starting" = "${file("${path.module}/files/upgrade-hook.sh")}\n${file("${path.module}/office-hooks.sh")}" },
    ) } }),
  ]
  timeout    = 6000
  depends_on = [kubernetes_manifest.db_external_secret, kubernetes_manifest.redis_external_secret, module.oidc_client_secret]
}

resource "kubernetes_config_map" "apache_tuning" {
  metadata {
    name      = "nextcloud-apache-tuning"
    namespace = kubernetes_namespace.nextcloud.metadata[0].name
  }
  data = {
    "mpm_prefork.conf" = <<-EOF
      # Tuned for Nextcloud on MySQL
      # Capped MaxRequestWorkers to prevent runaway Apache consuming all node CPU
      <IfModule mpm_prefork_module>
        StartServers            5
        MinSpareServers         3
        MaxSpareServers         10
        MaxRequestWorkers       30
        MaxConnectionsPerChild  500
      </IfModule>
    EOF
  }
}

# resource "kubernetes_config_map" "config" {
#   metadata {
#     name      = "config"
#    namespace = kubernetes_namespace.nextcloud.metadata[0].name

#     annotations = {
#       "reloader.stakater.com/match" = "true"
#     }
#   }

#   data = {
#     "conf.yml" = file("${path.module}/conf.yml")
#   }
# }

resource "kubernetes_persistent_volume_claim" "nextcloud_data_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "nextcloud-data-encrypted"
    namespace = kubernetes_namespace.nextcloud.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "20%"
      "resize.topolvm.io/storage_limit" = "100Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "20Gi"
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

module "nfs_nextcloud_backup_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "nextcloud-backup-host"
  namespace          = kubernetes_namespace.nextcloud.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/nextcloud-backup"
  storage_class_name = "nfs-pve"
}

module "nfs_pve_root_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "nextcloud-pve-nfs-root"
  namespace          = kubernetes_namespace.nextcloud.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs"
  storage            = "3000Gi"
  storage_class_name = "nfs-pve"
}

module "nfs_pve_ssd_root_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "nextcloud-pve-nfs-ssd-root"
  namespace          = kubernetes_namespace.nextcloud.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs-ssd"
  storage            = "100Gi"
  storage_class_name = "nfs-pve"
}

# Public share links (/s/<token>, /index.php/s/<token>) are what strangers and
# crawlers reach, opened in a real browser, so they get the Turnstile gate. The
# rest of Nextcloud stays on module.ingress without it: desktop and phone
# clients log in through Login Flow v2 in a webview and sync over WebDAV.
module "ingress_shares" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "app": Nextcloud checks the share token itself
  auth                    = "app"
  dns_type                = "none" # module.ingress owns the record
  namespace               = kubernetes_namespace.nextcloud.metadata[0].name
  name                    = "nextcloud-shares"
  full_host               = "nextcloud.viktorbarzin.me"
  ingress_path            = ["/s/", "/index.php/s/"]
  turnstile               = true
  service_name            = "nextcloud"
  tls_secret_name         = var.tls_secret_name
  port                    = 8080
  extra_middlewares       = ["traefik-nextcloud-rate-limit@kubernetescrd"]
  skip_default_rate_limit = true
  homepage_enabled        = false
  external_monitor        = false
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Native WebDAV / CalDAV / CardDAV clients (Nextcloud desktop+mobile apps,
  # calendar sync) use HTTP basic-auth + app passwords, not browser sessions.
  # Nextcloud has strong app-layer auth of its own.
  # auth = "app": Native WebDAV / CalDAV / CardDAV clients use HTTP Basic auth + app passwords; Nextcloud enforces app-layer authentication.
  auth      = "app"
  dns_type  = "proxied"
  namespace = kubernetes_namespace.nextcloud.metadata[0].name
  name      = "nextcloud"
  # No Turnstile gate: desktop/mobile Login Flow v2 and WebDAV clients (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile       = false
  tls_secret_name = var.tls_secret_name
  port            = 8080
  # Fix Apple CalDAV/CardDAV discovery (2026-07-19). Nextcloud's shipped
  # .htaccess redirects /.well-known/{caldav,carddav} -> /remote.php/dav/ but
  # builds the redirect from apache's own scheme; behind Traefik's TLS
  # termination apache sees http, so it emits an http:// Location. Apple's
  # ATS-hardened dataaccessd refuses the https->http downgrade, discovery fails
  # (405 "can't figure out its principalPath") and the account degrades to
  # read-only (reads work off cached collection URLs, writes never leave the
  # device). This middleware answers discovery at the ingress with a clean
  # https redirect, before the request reaches Nextcloud. See
  # kubernetes_manifest.wellknown_dav_redirect below.
  extra_middlewares = [
    "nextcloud-wellknown-dav@kubernetescrd",
    # The Files app's cold-load chunk burst overruns the default 10/50
    # limiter (blank page, 429s). Dedicated per-client 100/1000 chain defined
    # in stacks/traefik/modules/traefik/middleware.tf.
    "traefik-nextcloud-rate-limit@kubernetescrd",
  ]
  skip_default_rate_limit = true
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Nextcloud"
    "gethomepage.dev/description"  = "Cloud productivity suite"
    "gethomepage.dev/icon"         = "nextcloud.png"
    "gethomepage.dev/group"        = "Productivity"
    "gethomepage.dev/pod-selector" = ""
    "gethomepage.dev/widget.type"  = "nextcloud"
    "gethomepage.dev/widget.url"   = "https://nextcloud.viktorbarzin.me"
    # Placeholders that Homepage fills from its HOMEPAGE_VAR_* env (ExternalSecret
    # homepage-widget-secrets in stacks/homepage), so no state holds them.
    "gethomepage.dev/widget.username" = "{{HOMEPAGE_VAR_NEXTCLOUD_USERNAME}}"
    "gethomepage.dev/widget.password" = "{{HOMEPAGE_VAR_NEXTCLOUD_PASSWORD}}"
  }
}

# Traefik Middleware: answer CalDAV/CardDAV service discovery with a clean
# *https* redirect so Apple clients (dataaccessd) can resolve their principalPath
# and push writes. Referenced by module.ingress as
# "nextcloud-wellknown-dav@kubernetescrd" (Traefik cross-provider ref format
# "<namespace>-<name>@kubernetescrd"). Root cause + why this lives at Traefik
# rather than in Nextcloud: see the extra_middlewares comment on module.ingress.
resource "kubernetes_manifest" "wellknown_dav_redirect" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "wellknown-dav"
      namespace = kubernetes_namespace.nextcloud.metadata[0].name
    }
    spec = {
      redirectRegex = {
        # Match the full URL; capture the host so the redirect preserves it.
        regex       = "^https?://([^/]+)/\\.well-known/(caldav|carddav)/?$"
        replacement = "https://$${1}/remote.php/dav/"
        permanent   = true
      }
    }
  }
}

# Office hosts (specs/012-office-hosts): docs.viktorbarzin.me and
# sheets.viktorbarzin.me are two more names for this same Nextcloud. The bare
# name creates a blank file and opens it in Euro-Office, /home opens the
# Nextcloud Office list of that kind, and every other path is plain Nextcloud
# on that host. nextcloud.viktorbarzin.me keeps module.ingress unchanged, since
# sync apps, calendars and contacts use it.
locals {
  office_hosts = {
    docs   = { new_name = "Untitled document.docx", list = "documents" }
    sheets = { new_name = "Untitled spreadsheet.xlsx", list = "spreadsheets" }
  }
  # The Authentik application slug and OAuth2 client id, both "nextcloud".
  # authentik.tf and the start hook (through the env) read them from here.
  oidc_client_id     = "nextcloud"
  oidc_discovery_url = "https://authentik.viktorbarzin.me/application/o/${local.oidc_client_id}/.well-known/openid-configuration"

  # Authentik username -> Nextcloud uid for each person who may sign in with
  # Authentik. In Vault, not here, so the public repo holds nothing about
  # the people other than Viktor. Drives the Authentik group and uid claim in
  # authentik.tf and the Documents folders the start hook makes.
  linked_accounts = jsondecode(module.linked_accounts.value)
  # The uids are Nextcloud account names, not secret; nonsensitive keeps the
  # Helm values diff readable in a plan.
  office_linked_uids = nonsensitive(sort(values(local.linked_accounts)))
}

# Only this field reaches the state; the path also holds a Homepage password.
module "linked_accounts" {
  source = "../../modules/vault/kv_field"
  path   = "nextcloud"
  field  = "linked_accounts"
}

module "office_ingress" {
  source   = "../../modules/kubernetes/ingress_factory"
  for_each = local.office_hosts
  # auth = "app": the same Nextcloud as module.ingress; Nextcloud signs people in itself (password or "Log in with Authentik").
  auth            = "app"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.nextcloud.metadata[0].name
  name            = "nextcloud-${each.key}"
  full_host       = "${each.key}.viktorbarzin.me"
  turnstile       = false
  tls_secret_name = var.tls_secret_name
  port            = 8080
  service_name    = "nextcloud"
  # The two middlewares of module.ingress, then the /home redirect of
  # kubernetes_manifest.office_home below. The bare host's redirect is its own
  # route, kubernetes_manifest.office_new_route.
  extra_middlewares = [
    "nextcloud-wellknown-dav@kubernetescrd",
    "traefik-nextcloud-rate-limit@kubernetescrd",
    "nextcloud-office-home-${each.key}@kubernetescrd",
  ]
  skip_default_rate_limit = true
  # module.ingress has the one Nextcloud tile.
  homepage_enabled = false
}

# Share links on the office hosts get the same Turnstile gate as on the main
# host (module.ingress_shares). A link made on docs. carries docs.
module "office_ingress_shares" {
  source   = "../../modules/kubernetes/ingress_factory"
  for_each = local.office_hosts
  # auth = "app": Nextcloud checks the share token itself
  auth                    = "app"
  dns_type                = "none" # module.office_ingress owns the record
  namespace               = kubernetes_namespace.nextcloud.metadata[0].name
  name                    = "nextcloud-${each.key}-shares"
  full_host               = "${each.key}.viktorbarzin.me"
  ingress_path            = ["/s/", "/index.php/s/"]
  turnstile               = true
  service_name            = "nextcloud"
  tls_secret_name         = var.tls_secret_name
  port                    = 8080
  extra_middlewares       = ["traefik-nextcloud-rate-limit@kubernetescrd"]
  skip_default_rate_limit = true
  homepage_enabled        = false
  external_monitor        = false
}

# The bare office host creates a blank file: eurooffice's /new endpoint picks a
# free name (" (2)", ...) in /Documents and redirects to the editor. Signed
# out, Nextcloud sends the visitor to its login page first. 302, not 301, so
# a browser never caches a target that may change.
resource "kubernetes_manifest" "office_new" {
  for_each = local.office_hosts
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "office-new-${each.key}"
      namespace = kubernetes_namespace.nextcloud.metadata[0].name
    }
    spec = {
      redirectRegex = {
        regex       = "^https?://${each.key}\\.viktorbarzin\\.me/$"
        replacement = "https://${each.key}.viktorbarzin.me/apps/eurooffice/new?name=${replace(urlencode(each.value.new_name), "+", "%20")}&dir=/Documents"
        permanent   = false
      }
    }
  }
}

# Only a navigation from outside Nextcloud (typed, bookmarked, or a link on
# another site) takes the new-file redirect. Nextcloud's own header logo and
# the "Back to Nextcloud" button on its error pages link to "/", and a click on
# them sends `Sec-Fetch-Site: same-origin`; those requests miss this route and
# reach module.office_ingress, where Nextcloud sends "/" to its start page.
# A browser that sends no Sec-Fetch-Site still gets the redirect. Traefik
# ranks routers by rule length, so this rule outranks the ingress's
# Host && PathPrefix(`/`).
resource "kubernetes_manifest" "office_new_route" {
  for_each = local.office_hosts
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "nextcloud-${each.key}-new"
      namespace = kubernetes_namespace.nextcloud.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match = "Host(`${each.key}.viktorbarzin.me`) && Path(`/`) && !Header(`Sec-Fetch-Site`, `same-origin`)"
        kind  = "Rule"
        middlewares = [{
          name      = "office-new-${each.key}"
          namespace = kubernetes_namespace.nextcloud.metadata[0].name
        }]
        services = [{
          kind = "TraefikService"
          name = "noop@internal"
        }]
      }]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
  depends_on = [kubernetes_manifest.office_new]
}

# /home opens the Nextcloud Office list of that kind of file.
resource "kubernetes_manifest" "office_home" {
  for_each = local.office_hosts
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "office-home-${each.key}"
      namespace = kubernetes_namespace.nextcloud.metadata[0].name
    }
    spec = {
      redirectRegex = {
        regex       = "^https?://${each.key}\\.viktorbarzin\\.me/home/?$"
        replacement = "https://${each.key}.viktorbarzin.me/apps/office/${each.value.list}"
        permanent   = false
      }
    }
  }
}

# Client secret of the Authentik OAuth2 provider "nextcloud" (authentik.tf),
# generated into Vault (ADR-0046) and copied into Secret nextcloud-oidc, which
# the start hook (office-hooks.sh) reads from the env. Rotate by bumping
# wo_version.
module "oidc_client_secret" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/nextcloud/oidc"
  keys       = { client_secret = { length = 64 } }
  wo_version = 1
  external_secret = {
    namespace = kubernetes_namespace.nextcloud.metadata[0].name
    name      = "nextcloud-oidc"
  }
}


resource "kubernetes_config_map" "backup-script" {
  metadata {
    name      = "nextcloud-backup-script"
    namespace = kubernetes_namespace.nextcloud.metadata[0].name
  }

  data = {
    "backup.sh" = <<-EOF
      #!/bin/bash
      set -euo pipefail

      # Layout: one folder, /backup/current/, replaced as a whole by each run.
      # A run copies into .in-progress/ with --link-dest=current, so a file that
      # did not change since the last run becomes a hard link to its copy there
      # and costs no data and no new inode. Only when the copy has finished is
      # .in-progress renamed to current/; until then current/ is the last
      # complete run, and a run that fails is never the newest.
      #
      # Why a stable path and not dated folders: nfs-mirror (sdc to sda) and
      # offsite-sync-backup (sda to the Synology) compare by path. When each run
      # had a new YYYYMMDD_HHMMSS name and the old one was gone, they copied
      # all 8.8 GB and 18,000 files again every week, hard links or not. Under
      # one path an unchanged file keeps its name, size and mtime, so both
      # copy only the files that changed. Older versions are in daily-backup's
      # pvc-data (4 weekly copies of this PVC), so one copy here is enough.
      #
      # No maintenance mode: occ is not in this pod. For a quiesced copy, run
      #   kubectl exec -n nextcloud deployment/nextcloud -- php occ maintenance:mode --on
      BACKUP_DIR="/backup"
      DATA_DIR="/nextcloud-data"
      CURRENT="$BACKUP_DIR/current"
      NEXT="$BACKUP_DIR/.in-progress"
      PREVIOUS="$BACKUP_DIR/.previous"

      echo "Starting Nextcloud backup at $(date)"

      # A run that stopped between the two renames below left the last complete
      # copy at .previous/: put it back. With current/ present, .previous/ is
      # what a run that stopped just before deleting it left behind.
      if [ -d "$PREVIOUS" ]; then
        if [ -d "$CURRENT" ]; then rm -rf "$PREVIOUS"; else mv "$PREVIOUS" "$CURRENT"; fi
      fi

      set --
      if [ -d "$CURRENT" ]; then set -- --link-dest="$CURRENT"; fi

      # Copies config/, data/, custom_apps/ and the rest of the PVC root. Skips:
      #  - html/: the Nextcloud app code, reproducible from the pinned image
      #    (the real config is config/config.php; html/config/config.php is empty).
      #  - nextcloud.log*: capped at source by log_rotate_size; was 10 GB+.
      #  - the preview cache: regenerable thumbnails.
      # A leftover .in-progress/ from a failed run is reused; --delete removes
      # what is no longer in the source.
      echo "Backing up Nextcloud installation..."
      mkdir -p "$NEXT"
      rsync -a --delete --stats "$@" \
        --exclude='/html/' \
        --exclude='nextcloud.log' \
        --exclude='nextcloud.log.*' \
        --exclude='data/appdata_*/preview/' \
        "$DATA_DIR/" "$NEXT/"

      # The date of this copy, inside it, so it moves with the rename.
      date -u '+%Y-%m-%dT%H:%M:%SZ' > "$NEXT/.backup-completed"

      if [ -d "$CURRENT" ]; then mv "$CURRENT" "$PREVIOUS"; fi
      mv "$NEXT" "$CURRENT"

      # Only after the new copy is in place: remove everything else at the top,
      # that is .previous/ and the YYYYMMDD_HHMMSS folders of the old layout.
      find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 ! -name current -exec rm -rf {} +

      echo "Backup completed at $(date), stored at $CURRENT"
    EOF

    "restore.sh" = <<-EOF
      #!/bin/bash
      # Restore script - run manually when needed. Usage: ./restore.sh
      # Restores /backup/current, the newest complete run. On the PVE host the
      # same copy is /srv/nfs/nextcloud-backup/current, on sda
      # /mnt/backup/nextcloud-backup/current, and on the Synology
      # /volume1/Backup/Viki/pve-backup/nextcloud-backup/current. Older versions
      # are in daily-backup's pvc-data (docs/architecture/backup-dr.md).
      #
      # Before restoring, enable maintenance mode:
      #   kubectl exec -n nextcloud deployment/nextcloud -- php occ maintenance:mode --on
      # After restoring, disable it:
      #   kubectl exec -n nextcloud deployment/nextcloud -- php occ maintenance:mode --off

      set -euo pipefail

      BACKUP_PATH="/backup/current"
      DATA_DIR="/nextcloud-data"

      if [ ! -d "$BACKUP_PATH" ]; then
        echo "Backup not found: $BACKUP_PATH"
        exit 1
      fi

      echo "Restoring from $BACKUP_PATH, taken $(cat "$BACKUP_PATH/.backup-completed")"
      rsync -a --exclude='/.backup-completed' "$BACKUP_PATH/" "$DATA_DIR/"

      echo "Restore completed!"
      echo "Remember to run: kubectl exec -n nextcloud deployment/nextcloud -- php occ maintenance:mode --off"
    EOF
  }
}

resource "kubernetes_cron_job_v1" "nextcloud-backup" {
  metadata {
    name      = "nextcloud-backup"
    namespace = kubernetes_namespace.nextcloud.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "sunday" means every night that is a Sunday (UTC).
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "sunday"
    }
  }

  spec {
    schedule = "0 3 * * 0" # Sunday at 3 AM
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    concurrency_policy            = "Forbid"

    job_template {
      metadata {}
      spec {
        template {
          metadata {}
          spec {
            restart_policy = "OnFailure"

            # Backup mounts the same RWO PVC (proxmox-lvm-encrypted) as the
            # main nextcloud pod, so it MUST schedule on the same node — the
            # volume cannot attach to two nodes simultaneously. Without this
            # the backup pod is stuck in ContainerCreating until cron retries.
            affinity {
              pod_affinity {
                required_during_scheduling_ignored_during_execution {
                  label_selector {
                    match_labels = {
                      "app.kubernetes.io/name"     = "nextcloud"
                      "app.kubernetes.io/instance" = "nextcloud"
                    }
                  }
                  topology_key = "kubernetes.io/hostname"
                  namespaces   = [kubernetes_namespace.nextcloud.metadata[0].name]
                }
              }
            }

            container {
              name  = "backup"
              image = "alpine:latest"

              command = ["/bin/sh", "-c", "apk add --no-cache rsync bash && /scripts/backup.sh"]

              volume_mount {
                name       = "nextcloud-data"
                mount_path = "/nextcloud-data"
              }

              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }

              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
              }
            }

            volume {
              name = "nextcloud-data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.nextcloud_data_encrypted.metadata[0].name
              }
            }

            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_nextcloud_backup_host.claim_name
              }
            }

            volume {
              name = "scripts"
              config_map {
                name         = kubernetes_config_map.backup-script.metadata[0].name
                default_mode = "0755"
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

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
