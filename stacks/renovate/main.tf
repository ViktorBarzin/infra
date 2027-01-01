# Renovate: lands third-party version bumps on viktor/infra master, one per run,
# every 3 hours (skipped while the rails have not handled the last bump). It
# runs in one long-lived pod, Deployment renovate (since 2026-12-29), whose
# loop (files/renovate-loop.sh) starts a run on each slot and keeps the
# renovate-cache page cache warm between runs.
#
# A second CronJob, renovate-apps (bottom of this file), updates first-party app
# repos: bun.lock dependencies on the default app stack (app-stack
# docs/adr/0001-default-app-stack.md, "Delivery") and, since 2026-12-08, the
# Dockerfile FROM lines of every first-party image repo. Its own config
# (files/config-apps.js), repo list, run limit and cache. It shares the renovate-bot account, the renovate-env Secret and the
# wrapper script with the infra job, and changes nothing about that job.
#
# Software-currency design (docs/plans/2026-10-09-software-currency-design.md,
# "Phase 3") and ADR-0030. Renovate reads renovate.json5 at the repo root and
# the rails' ignore list in renovate/ignored-versions.json, pushes one bump as
# the renovate-bot Forgejo account, and the Woodpecker pipeline applies it.
# Runbook: docs/runbooks/renovate.md.
#
# Out of band (Forgejo admin API, 2026-10-10, not Terraform-managed, same as
# the infra-agent bot): the renovate-bot account, its write access on
# viktor/infra, its entry on master's push whitelist, and the PAT stored at
# secret/renovate (forgejo_token). Added 2026-10-11 with Viktor's OK: its entry
# on master's merge whitelist, so the PR Renovate opens when a fast-forward
# loses a race with another push (PR #113) can be merged by Renovate itself.
#
# A third CronJob, renovate-cloud-apps (bottom of this file), updates Cloud
# Users' App repos (Cloud backlog B13, decision V13): repos found by the
# Forgejo topic cloud-app, every update in one weekly pull request, merged
# only when every commit status, Cloud's check build cloud/build among
# them, is success (files/config-cloud-apps.js). It runs as its own
# restricted Forgejo account, cloud-renovate, from its own Secret
# renovate-cloud-env, which holds that token only: Users enrol their own
# repos, so it must not hold renovate-bot's token or the GitHub and Docker
# Hub ones. It shares only the image and the wrapper.
#
# Kyverno: the image is referenced as docker.io/renovate/renovate, which the
# existing "docker.io/*" entry in require-trusted-registries already admits.

variable "suspended" {
  type        = bool
  description = "Kill switch. true scales the renovate Deployment to 0 replicas: no Renovate run starts until it is false."
  # Unsuspended 2026-10-11 (software-currency wave 6). Set back to true to stop Renovate.
  default = false
}

variable "apps_suspended" {
  type        = bool
  description = "Kill switch for the renovate-apps CronJob only. true suspends it; the infra job is unaffected."
  default     = false
}

variable "apps_schedule" {
  type = string
  # Every 6 hours at :47, the same minute as the 3-hourly infra job, so every
  # other infra run starts beside it. The infra pod's 1Gi stays requested
  # between runs; with this job and renovate-cloud-apps (768Mi each) the
  # namespace requests 2.5Gi of its 3Gi quota.
  default = "47 */6 * * *"
}

variable "cloud_apps_suspended" {
  type        = bool
  description = "Kill switch for the renovate-cloud-apps CronJob only. true suspends it; the other jobs are unaffected."
  # On since 2026-11-17, after the Operator steps in docs/runbooks/cloud.md
  # ("Renovate on App repos") made cloud-renovate and its token. Set back to
  # true to stop it.
  default = false
}

variable "cloud_apps_schedule" {
  type = string
  # Every 2 hours at :07. Renovate opens or updates branches only inside its
  # own window (Monday 00:00-05:59 UTC, config-cloud-apps.js), so 3 runs a
  # week create the pull requests; the other runs merge the ones whose check
  # build passed since, within 2 hours. At :07 a run overlaps at most one of
  # the other two jobs, inside the namespace's 3Gi request quota.
  default = "7 */2 * * *"
}

# The infra job's slots: every run_every_hours hours at minute run_at_minute,
# UTC (files/renovate-loop.sh; the hours must divide 24). The history below
# is that of the CronJob schedule these replaced on 2026-12-29.
variable "run_every_hours" {
  type    = number
  default = 3
}

variable "run_at_minute" {
  type    = number
  default = 47
  # One long-lived pod instead of the CronJob (2026-12-29, Viktor: "Yes, warm
  # long-lived pod"). Each Job pod mounted renovate-cache with a cold page
  # cache and a full run read about 62k blocks of 4.7 KiB from the SAS
  # mirror; the pod keeps the volume mounted, so later runs read from its
  # page cache. Same slots as before.
  #
  # Every 3 hours at :47 (2026-12-29, Viktor, the R730 SAS IO cuts). Each
  # run's fresh pod mounts renovate-cache with a cold page cache and a full
  # run reads about 62k small blocks: 12.5 reads/s on the SAS mirror at
  # hourly, about 4 at 3-hourly (docs/research/2026-12-29-r730-host-io/sas.md).
  # Cost: the ceiling falls from 24 to 8 bumps a day; 1 to 9 landed a day
  # from 2026-12-22 to 2026-12-29. The :47 minute and the marker check below
  # are unchanged.
  #
  # Every hour at :47 (2026-12-27, ADR-0064). An infra push starts nothing:
  # the Scheduled run at :00 applies the bump, and the rails hand it to its
  # verify pipeline and move their marker by about :25. run-renovate.sh skips
  # a run while the last bump is not handled yet (RAILS_MARKER_CHECK), so a
  # run soon after :00 would skip whenever that run took longer, and land a
  # bump every two hours. At :47 the run has had 47 minutes.
  #
  # Every hour (2026-11-05). At every 2 hours the queue held 29 to 34 updates
  # from 2026-10-21 to 2026-11-05 while landing 11 to 12 a day, the ceiling,
  # so it never drained and majors never reached the front. Hourly doubles the
  # ceiling to about 24 a day; the calm gate and the wait for the last bump
  # still hold each bump to its own apply, so a run whose predecessor is still
  # settling lands nothing. Viktor chose this over grouping shared base images
  # across stacks, which would verify ~20 stacks per commit and revert them
  # all on one failing check.
  #
  # Every 2 hours (2026-10-21). Every 6 hours from 2026-10-15 left 34 updates
  # queued: at one bump per run that is at most 4 a day, fewer when the calm
  # gate skips a night run, and new releases arrived about as fast. Every 10
  # minutes from 2026-10-11 to 2026-10-15 cleared the first backlog but drove
  # node4's VM disk from 27-70 to 67-199 GB/day on the shared sdc HDD. The disk
  # load comes from the bumps that land, not from runs that land nothing (those
  # read the lookup cache), so 2 hours gives about 12 bumps a day while each
  # one keeps its own pipeline, backup, verify and RENOVATE_MIN_GAP. Viktor
  # chose this over raising prCommitsPerRunLimit, which would push several
  # bumps per run and let their pipelines cancel each other. The wrapper still
  # skips a run while an infra pipeline is running or queued.
}

locals {
  namespace = "renovate"
  # Slim image: datasource lookups are plain HTTP inside Node, and infra has
  # no lock files, so the 2.6 GB -full image adds nothing. Renovate bumps this
  # pin itself, at most once a week (renovate.json5).
  image = "docker.io/renovate/renovate:45.56.3@sha256:84a8f1b50ce8b643aa1656d49ae5ef7183d7d887bc00f1d1e8fa7152c0a1a432"
  labels = {
    app = "renovate"
  }
}

locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "renovate" {
  metadata {
    name = local.namespace
    labels = merge({
      # Aux tier: aux quota (2 CPU / 3Gi requests).
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# The Deployment sets no priority class. Its pod takes the namespace's class,
# nice-to-have, which ci step pods can preempt; Viktor chose that on
# 2026-12-27 (ADR-0066). A preempted pod is recreated and starts with a cold
# cache once. files/run-renovate.sh says what to do if preemptions mid-run
# return. From 2026-10-11 to 2026-12-27 it had its own renovate class
# (400000, never preempts).

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "renovate-env"
      namespace = kubernetes_namespace.renovate.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "renovate-env"
      }
      data = [
        {
          # renovate-bot's PAT: repo rw, user r, issue rw, organization r.
          secretKey = "RENOVATE_TOKEN"
          remoteRef = { key = "renovate", property = "forgejo_token" }
        },
        {
          # read:packages only, no write scope. Used for github.com release
          # notes and the authenticated GitHub API rate limit.
          secretKey = "RENOVATE_GITHUB_COM_TOKEN"
          remoteRef = { key = "viktor", property = "ghcr_pull_token" }
        },
        {
          # The Docker Hub account the registry pull-through cache already
          # uses (playbooks/registry-cache.yml). Anonymous lookups share the
          # home IP's 100 manifest requests per hour; two dry runs used it up
          # on 2026-10-11. config.js adds a docker.io hostRule when both are set.
          secretKey = "DOCKERHUB_USERNAME"
          remoteRef = { key = "registry-cache", property = "dockerhub_username" }
        },
        {
          secretKey = "DOCKERHUB_TOKEN"
          remoteRef = { key = "registry-cache", property = "dockerhub_token" }
        },
      ]
    }
  }
}

resource "kubernetes_config_map" "renovate" {
  metadata {
    name      = "renovate"
    namespace = kubernetes_namespace.renovate.metadata[0].name
  }
  data = {
    "config.js"        = file("${path.module}/files/config.js")
    "renovate-loop.sh" = file("${path.module}/files/renovate-loop.sh")
    "run-renovate.sh"  = file("${path.module}/files/run-renovate.sh")
    "cve-priority.js"  = file("${path.module}/files/cve-priority.js")
    # After each successful run: pending fixes for images with CVEs, read from
    # Renovate's report, for the UpgradeFixNotLanded alert (2026-11-10).
    "cve-fix-pending.js" = file("${path.module}/files/cve-fix-pending.js")
  }
}

# Repo clone (persistRepoData), repository cache and package lookup cache, so
# a run does not re-clone or re-query every registry. The renovate pod keeps
# it mounted between runs, so a run reads it from the page cache. Holds only
# public data (the infra repo is public, secrets in it are git-crypt
# ciphertext) and is rebuilt by the next run if lost, so it has no backup.
resource "kubernetes_persistent_volume_claim" "cache" {
  wait_until_bound = false
  metadata {
    name      = "renovate-cache"
    namespace = kubernetes_namespace.renovate.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "20Gi"
    }
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    # SAS since 2026-12-12: off the SSD to spare its wear (it wrote ~4 GB/day
    # here) and off sdc's reads (docs/architecture/storage.md).
    storage_class_name = "proxmox-lvm-sas-cache"
    resources {
      requests = { storage = "5Gi" }
    }
  }
  lifecycle {
    # pvc-autoresizer grows this PVC; do not shrink it back on apply.
    # After its first resize pvc-autoresizer also leaves
    # resize.topolvm.io/pre_capacity_bytes on the PVC for good; Terraform must
    # not strip it, or every resize shows as drift (DriftUnaddressed).
    ignore_changes = [
      spec[0].resources[0].requests,
      metadata[0].annotations["resize.topolvm.io/pre_capacity_bytes"],
    ]
  }
}

# The infra job reads the Renovate rails marker, ConfigMap
# woodpecker/renovate-rails, to skip a run while the last bump is not handled
# (files/run-renovate.sh, RAILS_MARKER_CHECK). This account may read that one
# ConfigMap and nothing else; the apps and cloud-apps CronJobs keep the
# namespace's default account.
resource "kubernetes_service_account" "renovate" {
  metadata {
    name      = "renovate"
    namespace = kubernetes_namespace.renovate.metadata[0].name
  }
}

resource "kubernetes_role" "rails_marker_reader" {
  metadata {
    name      = "renovate-rails-marker-reader"
    namespace = "woodpecker"
  }
  rule {
    api_groups     = [""]
    resources      = ["configmaps"]
    resource_names = ["renovate-rails"]
    verbs          = ["get"]
  }
}

resource "kubernetes_role_binding" "rails_marker_reader" {
  metadata {
    name      = "renovate-rails-marker-reader"
    namespace = "woodpecker"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.rails_marker_reader.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.renovate.metadata[0].name
    namespace = kubernetes_namespace.renovate.metadata[0].name
  }
}

# The infra job: one long-lived pod (2026-12-29; a CronJob before). The loop
# in files/renovate-loop.sh sleeps to the next slot and starts
# files/run-renovate.sh, the same wrapper the CronJob ran, with the same gates
# and Pushgateway metrics. Recreate, because renovate-cache is ReadWriteOnce.
resource "kubernetes_deployment" "renovate" {
  metadata {
    name      = "renovate"
    namespace = kubernetes_namespace.renovate.metadata[0].name
    labels    = local.labels
  }
  spec {
    replicas = var.suspended ? 0 : 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.labels
    }
    template {
      metadata {
        labels = local.labels
      }
      spec {
        priority_class_name  = local.rg.class
        service_account_name = kubernetes_service_account.renovate.metadata[0].name
        security_context {
          # The image runs as uid 12021; fsGroup makes the cache PVC writable.
          fs_group = 12021
          # Only chown the volume when its root has the wrong group. The
          # default (Always) re-chowned all ~12,000 cache files on every pod
          # start, which took about 10 minutes per run on 2026-10-11.
          fs_group_change_policy = "OnRootMismatch"
        }
        container {
          name  = "renovate"
          image = local.image
          # The image entrypoint (renovate-entrypoint.sh) initialises
          # containerbase and execs the loop, which starts run-renovate.sh
          # on each slot. Extra args are passed through to renovate.
          args = ["/opt/renovate/renovate-loop.sh"]
          env_from {
            secret_ref {
              name = "renovate-env"
            }
          }
          env {
            name  = "RUN_EVERY_HOURS"
            value = tostring(var.run_every_hours)
          }
          env {
            name  = "RUN_AT_MINUTE"
            value = tostring(var.run_at_minute)
          }
          env {
            # A run still going after 25 minutes is stopped and recorded as
            # failed; the CronJob's Job had activeDeadlineSeconds 1500.
            name  = "RENOVATE_DEADLINE"
            value = "1500"
          }
          env {
            name  = "RENOVATE_CONFIG_FILE"
            value = "/opt/renovate/config.js"
          }
          env {
            name  = "LOG_LEVEL"
            value = "info"
          }
          env {
            # Skip the run while the last Renovate bump is not handled by
            # the rails yet (files/run-renovate.sh).
            name  = "RAILS_MARKER_CHECK"
            value = "1"
          }
          env {
            name  = "RENOVATE_INSTANCE"
            value = "infra"
          }
          env {
            # Order pending updates by fixable Critical/High CVE count
            # from Trivy (files/cve-priority.js, 2026-11-04; known-exploited
            # CVEs first since 2026-12-21), and after a
            # successful run push the pending fixes for images with CVEs
            # (files/cve-fix-pending.js, 2026-11-10).
            name  = "CVE_PRIORITY"
            value = "1"
          }
          env {
            # Saturday (UTC): pending majors go ahead of everything but fixes
            # for known-exploited CVEs (2026-12-21), so
            # they do not wait behind a queue that never empties
            # (files/cve-priority.js, 2026-11-05). 0 = Sunday ... 6 = Saturday.
            name  = "MAJORS_FIRST_WEEKDAY"
            value = "6"
          }
          volume_mount {
            name       = "config"
            mount_path = "/opt/renovate"
            read_only  = true
          }
          volume_mount {
            name       = "cache"
            mount_path = "/tmp/renovate"
          }
          resources {
            # A run's working set peaked at 0.8-1.2 GB (Job pods, 2026-12-27
            # to 2026-12-29). Between runs the pod holds only the page cache
            # of renovate-cache, about 300 MB (62k blocks of 4.7 KiB). The
            # request covers that cache and a typical run, so the scheduler
            # counts the memory the pod keeps; the limit leaves the cache
            # about 1.5 GB above a run's peak, so a run does not evict it.
            requests = {
              cpu    = "250m"
              memory = "1Gi"
            }
            limits = {
              memory = "3Gi"
            }
          }
        }
        volume {
          name = "config"
          config_map {
            name         = kubernetes_config_map.renovate.metadata[0].name
            default_mode = "0755"
          }
        }
        volume {
          name = "cache"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.cache.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_manifest.external_secret]
}

# ---------------------------------------------------------------------------
# renovate-apps: app repos (ADR-0001 Delivery row, 2026-10-16) and, since
# 2026-12-08, the Dockerfile FROM lines of every first-party image repo.
# Repo list, landing policy, 3-day npm wait and the TanStack Start/Router hold
# live in files/config-apps.js. Same image pin as the infra job, so Renovate's
# weekly self-bump moves both.
# ---------------------------------------------------------------------------

resource "kubernetes_config_map" "renovate_apps" {
  metadata {
    name      = "renovate-apps"
    namespace = kubernetes_namespace.renovate.metadata[0].name
  }
  data = {
    "config.js"       = file("${path.module}/files/config-apps.js")
    "run-renovate.sh" = file("${path.module}/files/run-renovate.sh")
  }
}

# The clone of the repo in progress (config-apps.js deletes each when it moves
# on), lookup cache, the OSV database and the Bun binary containerbase
# installs (binarySource=install). Public data, rebuilt by the next run if
# lost, so no backup. Separate from renovate-cache: both are RWO, and sharing
# one would tie the two jobs to the same node.
resource "kubernetes_persistent_volume_claim" "apps_cache" {
  wait_until_bound = false
  metadata {
    name      = "renovate-apps-cache"
    namespace = kubernetes_namespace.renovate.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "20Gi"
    }
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    # SAS since 2026-12-12: off the SSD to spare its wear (it wrote ~4 GB/day
    # here) and off sdc's reads (docs/architecture/storage.md).
    storage_class_name = "proxmox-lvm-sas-cache"
    resources {
      requests = { storage = "5Gi" }
    }
  }
  lifecycle {
    # pvc-autoresizer grows this PVC; do not shrink it back on apply.
    # After its first resize pvc-autoresizer also leaves
    # resize.topolvm.io/pre_capacity_bytes on the PVC for good; Terraform must
    # not strip it, or every resize shows as drift (DriftUnaddressed).
    ignore_changes = [
      spec[0].resources[0].requests,
      metadata[0].annotations["resize.topolvm.io/pre_capacity_bytes"],
    ]
  }
}

resource "kubernetes_cron_job_v1" "renovate_apps" {
  metadata {
    name      = "renovate-apps"
    namespace = kubernetes_namespace.renovate.metadata[0].name
    labels    = { app = "renovate-apps" }
  }
  spec {
    schedule                      = var.apps_schedule
    suspend                       = var.apps_suspended
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {
        labels = { app = "renovate-apps" }
      }
      spec {
        backoff_limit = 0
        # 50 minutes: 40 repos since 2026-12-08 (6 before). A run with 6 took
        # 2-3 minutes; a repo's first run clones it and looks up every pin.
        active_deadline_seconds    = 3000
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "renovate-apps" }
          }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            security_context {
              fs_group               = 12021
              fs_group_change_policy = "OnRootMismatch"
            }
            container {
              name  = "renovate"
              image = local.image
              args  = ["/opt/renovate/run-renovate.sh"]
              env_from {
                secret_ref {
                  name = "renovate-env"
                }
              }
              env {
                name  = "RENOVATE_CONFIG_FILE"
                value = "/opt/renovate/config.js"
              }
              env {
                name  = "LOG_LEVEL"
                value = "info"
              }
              # Pushgateway group job="renovate", instance="apps". The
              # RenovateNotSucceeding alert reads instance="infra" only.
              env {
                name  = "RENOVATE_INSTANCE"
                value = "apps"
              }
              # The rails hold cool-down is about infra bumps; app repos do not
              # wait on it. No RAILS_MARKER_CHECK either: app bumps do not go
              # through the infra rails.
              # The etcd calm gate stays on.
              env {
                name  = "RAILS_HOLD_COOLDOWN"
                value = "0"
              }
              volume_mount {
                name       = "config"
                mount_path = "/opt/renovate"
                read_only  = true
              }
              volume_mount {
                name       = "cache"
                mount_path = "/tmp/renovate"
              }
              resources {
                requests = {
                  cpu    = "250m"
                  memory = "768Mi"
                }
                limits = {
                  memory = "3Gi"
                }
              }
            }
            volume {
              name = "config"
              config_map {
                name         = kubernetes_config_map.renovate_apps.metadata[0].name
                default_mode = "0755"
              }
            }
            volume {
              name = "cache"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.apps_cache.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
  depends_on = [kubernetes_manifest.external_secret]
}

# ---------------------------------------------------------------------------
# renovate-cloud-apps: Cloud Users' App repos (Cloud backlog B13, 2026-11-17).
# Repos come from the Forgejo topic cloud-app, which `cloud new` and `cloud
# renovate enable` set with the User's own token, together with
# cloud-renovate as a Write collaborator. The merge gate and the weekly group live in
# files/config-cloud-apps.js. Same image pin as the other jobs. No Woodpecker
# guard (Cloud builds App repos) and no rails cool-down; the etcd calm gate
# stays on.
# ---------------------------------------------------------------------------

# cloud-renovate's PAT (write:repository, read:user, write:issue), made by
# an Operator with Forgejo's in-pod CLI (docs/runbooks/cloud.md, "Renovate
# on App repos"). The only key: this job gets no other credential.
resource "kubernetes_manifest" "cloud_apps_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "renovate-cloud-env"
      namespace = kubernetes_namespace.renovate.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "renovate-cloud-env"
      }
      data = [
        {
          secretKey = "RENOVATE_TOKEN"
          remoteRef = { key = "renovate-cloud", property = "forgejo_token" }
        },
      ]
    }
  }
}

resource "kubernetes_config_map" "renovate_cloud_apps" {
  metadata {
    name      = "renovate-cloud-apps"
    namespace = kubernetes_namespace.renovate.metadata[0].name
  }
  data = {
    "config.js"       = file("${path.module}/files/config-cloud-apps.js")
    "run-renovate.sh" = file("${path.module}/files/run-renovate.sh")
  }
}

# Repo clones, lookup cache and the tools containerbase installs. Public or
# per-User repo data that the next run rebuilds if lost, so no backup. Its
# own PVC: the caches are RWO, and sharing one would tie the jobs to a node.
resource "kubernetes_persistent_volume_claim" "cloud_apps_cache" {
  wait_until_bound = false
  metadata {
    name      = "renovate-cloud-apps-cache"
    namespace = kubernetes_namespace.renovate.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "20Gi"
    }
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    # SAS since 2026-12-12, like the other two renovate caches.
    storage_class_name = "proxmox-lvm-sas-cache"
    resources {
      requests = { storage = "5Gi" }
    }
  }
  lifecycle {
    # pvc-autoresizer grows this PVC; do not shrink it back on apply.
    # After its first resize pvc-autoresizer also leaves
    # resize.topolvm.io/pre_capacity_bytes on the PVC for good; Terraform must
    # not strip it, or every resize shows as drift (DriftUnaddressed).
    ignore_changes = [
      spec[0].resources[0].requests,
      metadata[0].annotations["resize.topolvm.io/pre_capacity_bytes"],
    ]
  }
}

resource "kubernetes_cron_job_v1" "renovate_cloud_apps" {
  metadata {
    name      = "renovate-cloud-apps"
    namespace = kubernetes_namespace.renovate.metadata[0].name
    labels    = { app = "renovate-cloud-apps" }
  }
  spec {
    schedule                      = var.cloud_apps_schedule
    suspend                       = var.cloud_apps_suspended
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {
        labels = { app = "renovate-cloud-apps" }
      }
      spec {
        backoff_limit              = 0
        active_deadline_seconds    = 1500
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "renovate-cloud-apps" }
          }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            security_context {
              fs_group               = 12021
              fs_group_change_policy = "OnRootMismatch"
            }
            container {
              name  = "renovate"
              image = local.image
              args  = ["/opt/renovate/run-renovate.sh"]
              env_from {
                secret_ref {
                  name = "renovate-cloud-env"
                }
              }
              env {
                name  = "RENOVATE_CONFIG_FILE"
                value = "/opt/renovate/config.js"
              }
              env {
                name  = "LOG_LEVEL"
                value = "info"
              }
              # Pushgateway group job="renovate", instance="cloud-apps", read by
              # the RenovateCloudAppsNotSucceeding alert (stacks/monitoring).
              env {
                name  = "RENOVATE_INSTANCE"
                value = "cloud-apps"
              }
              env {
                name  = "RAILS_HOLD_COOLDOWN"
                value = "0"
              }
              volume_mount {
                name       = "config"
                mount_path = "/opt/renovate"
                read_only  = true
              }
              volume_mount {
                name       = "cache"
                mount_path = "/tmp/renovate"
              }
              resources {
                requests = {
                  cpu    = "250m"
                  memory = "768Mi"
                }
                limits = {
                  memory = "3Gi"
                }
              }
            }
            volume {
              name = "config"
              config_map {
                name         = kubernetes_config_map.renovate_cloud_apps.metadata[0].name
                default_mode = "0755"
              }
            }
            volume {
              name = "cache"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.cloud_apps_cache.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
  depends_on = [kubernetes_manifest.cloud_apps_external_secret]
}
