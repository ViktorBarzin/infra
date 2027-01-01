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
# reinstalled). Leave eurooffice out of app:update (update the others one by
# one with `occ app:update <app>`): files/connector-sync.sh copies our build
# (local.connector_image) over custom_apps/eurooffice at every start, so an
# app-store release would only hold until the next start and leave the
# database ahead of the code. A new connector release comes in through
# images/eurooffice-nextcloud instead. Maintenance mode answers 503 to every request, so after 10
# minutes of it HighServiceErrorRate and IngressErrorRate5xxHigh fire for
# nextcloud; during a supervised window that is expected.
# Never set this below the version in the DB; Nextcloud refuses a downgrade.
variable "nextcloud_image_tag" {
  type = string
  # renovate: datasource=docker depName=docker.io/library/nextcloud
  default = "35.0.4"
}

# The eurooffice app (the Euro-Office connector), built by
# .github/workflows/build-eurooffice-nextcloud.yml from images/eurooffice-nextcloud:
# the upstream release tag with our patches. chart_values.yaml mounts it
# read-only at /opt/eurooffice-app as an image volume, and
# files/connector-sync.sh copies it over custom_apps/eurooffice on the PVC at
# every start (why not a mount there: the header of that file). Renovate moves the digest after each GitHub build; a new
# digest changes the pod spec, so Nextcloud restarts (Recreate, about 1-2 min).
# A new connector version makes the next start run an app-only `occ upgrade`
# (files/upgrade-hook.sh, before-starting).
locals {
  connector_image = "ghcr.io/viktorbarzin/eurooffice-nextcloud:latest@sha256:0cb2b7a92eacf60a5f32063a58d5f1d6dfaf13c831f0245ecada9f37891eb611"
}


locals {
  rg = local.restart_groups.user_facing # the restart group of every namespace and pod here
}

resource "kubernetes_namespace" "nextcloud" {
  metadata {
    name = "nextcloud"
    labels = merge({
      "istio-injection" : "disabled"
      tier                                    = local.tiers.edge
      "resource-governance/custom-limitrange" = "true"
      "resource-governance/custom-quota"      = "true"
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

  repository = "oci://ghcr.io/nextcloud/helm"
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
      connector_image    = local.connector_image
      prepare_hosts      = { for host, office in local.office_hosts : "${host}.viktorbarzin.me" => office.kind }
      trusted_domains    = concat(["localhost", "nextcloud.viktorbarzin.me"], [for k in keys(local.office_hosts) : "${k}.viktorbarzin.me"])
      linked_uids        = join(" ", local.office_linked_uids)
      oidc_client_id     = local.oidc_client_id
      oidc_discovery_url = local.oidc_discovery_url
    }),
    # One script as three entrypoint hooks: an image upgrade that stops halfway
    # (probe kill, rollout, node drain, failed migration) is finished on the
    # next container start, and the maintenance flag goes back to what it was
    # before the upgrade. Why and how: the header of files/upgrade-hook.sh.
    # The chart mounts one script per hook, so before-starting is
    # files/connector-sync.sh (our connector build into custom_apps), then the
    # upgrade hook, which runs the app-only upgrade a new build needs, then
    # office-hooks.sh (the office hosts' Nextcloud settings),
    # which needs an upgrade that has finished. The entrypoint runs it as
    # www-data on every start, before Apache; a non-zero exit stops the
    # container. A change to either file restarts the pod (the chart's
    # hooks-hash annotation).
    yamlencode({ nextcloud = { hooks = merge(
      { for hook in ["pre-upgrade", "post-upgrade"] : hook => file("${path.module}/files/upgrade-hook.sh") },
      { "before-starting" = "${file("${path.module}/files/connector-sync.sh")}\n${file("${path.module}/files/upgrade-hook.sh")}\n${file("${path.module}/office-hooks.sh")}" },
    ) } }),
    # ADR-0066: the chart's default class for every pod it makes, so a pod
    # created while Kyverno is down still carries the namespace's class.
    yamlencode({ priorityClassName = local.rg.class }),
  ]
  timeout    = 6000
  depends_on = [kubernetes_manifest.db_external_secret, kubernetes_manifest.redis_external_secret, module.oidc_client_secret, kubernetes_config_map.office_hosts_app]

  lifecycle {
    # An image volume that cannot be pulled keeps the new pod from starting,
    # and Recreate has already stopped the old one. Fail the plan instead.
    precondition {
      condition     = can(regex("@sha256:[0-9a-f]{64}$", local.connector_image)) && !endswith(local.connector_image, "@sha256:${join("", [for i in range(64) : "0"])}")
      error_message = "local.connector_image needs the real digest of a pushed ghcr.io/viktorbarzin/eurooffice-nextcloud build, not a placeholder."
    }
  }
}

resource "kubernetes_config_map" "apache_tuning" {
  metadata {
    name      = "nextcloud-apache-tuning"
    namespace = kubernetes_namespace.nextcloud.metadata[0].name
  }
  data = {
    "mpm_prefork.conf" = <<-EOF
      # Tuned for Nextcloud.
      # MaxRequestWorkers is capped so Apache cannot take all of the node's
      # CPU, and it must stay under the Postgres role's connection_limit (32,
      # stacks/dbaas) because each worker keeps one connection (dbpersistent).
      # All 30 workers stay started: one page load asks for about 70 files at
      # once, and prefork forks missing workers at 1, 2, 4, 8 per second. With
      # 10 spare workers that burst took 5.0 s; with 30 started, 0.38 s.
      <IfModule mpm_prefork_module>
        StartServers            30
        MinSpareServers         30
        MaxSpareServers         31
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
# name and /home open the person's Documents folder in Files, the list
# docs.google.com shows, with Files' menu per file; /new opens a blank file in Euro-Office, as docs.new
# does; every other path is plain Nextcloud on that host. nextcloud.viktorbarzin.me keeps module.ingress unchanged, since
# sync apps, calendars and contacts use it.
locals {
  office_hosts = {
    docs   = { kind = "docx" }
    sheets = { kind = "xlsx" }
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
  # The two middlewares of module.ingress, then the list and new-file
  # redirects of kubernetes_manifest.office_home and office_new below.
  extra_middlewares = [
    "nextcloud-wellknown-dav@kubernetescrd",
    "traefik-nextcloud-rate-limit@kubernetescrd",
    "nextcloud-office-home-${each.key}@kubernetescrd",
    "nextcloud-office-new-${each.key}@kubernetescrd",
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
}

# /new opens a blank file: the office_hosts app (office_hosts_app/,
# kubernetes_config_map.office_hosts_app) reopens the newest untouched blank
# of that kind in /Documents, or has Euro-Office create one, and opens it in
# the editor. Signed out, Nextcloud sends the visitor to its login page first.
# No Nextcloud page links to /new, so clicks inside Nextcloud never create a
# file. 302, not 301, so a browser never caches a target that may change.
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
        regex       = "^https?://${each.key}\\.viktorbarzin\\.me/new/?$"
        replacement = "https://${each.key}.viktorbarzin.me/apps/office_hosts/new?kind=${each.value.kind}"
        permanent   = false
      }
    }
  }
}

# The bare host and /home open the Documents folder in Files, where /new puts
# files, with Files' per-file menu (rename, move, delete, share). The Office
# app's list has no such menu. Nextcloud's own logo links to "/", so on an
# office host it leads back to the folder.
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
        regex       = "^https?://${each.key}\\.viktorbarzin\\.me/(home/?)?$"
        replacement = "https://${each.key}.viktorbarzin.me/apps/files/files?dir=/Documents"
        permanent   = false
      }
    }
  }
}

# The office_hosts Nextcloud app (office_hosts_app/), the office hosts'
# /new entry point. Mounted read-only at custom_apps/office_hosts
# (chart_values.yaml); office-hooks.sh enables it. Reloader restarts the pod
# when the code changes, so PHP never runs a half-updated copy.
resource "kubernetes_config_map" "office_hosts_app" {
  metadata {
    name      = "nextcloud-office-hosts-app"
    namespace = kubernetes_namespace.nextcloud.metadata[0].name
  }
  data = {
    "info.xml"          = file("${path.module}/office_hosts_app/appinfo/info.xml")
    "routes.php"        = file("${path.module}/office_hosts_app/appinfo/routes.php")
    "NewController.php" = file("${path.module}/office_hosts_app/lib/Controller/NewController.php")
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


# Backups: daily-backup on the Proxmox host copies this PVC every night
# from its LVM snapshot to /mnt/backup/pvc-data/<week>/nextcloud/
# nextcloud-data-encrypted/ (4 weekly versions, then the Synology), without
# html/, custom_apps/ and the preview thumbnails, which Nextcloud rebuilds.
# The Sunday nextcloud-backup CronJob that copied the same files to
# /srv/nfs/nextcloud-backup was retired on 2026-12-28. Restore:
# docs/runbooks/restore-pvc-from-backup.md.

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
