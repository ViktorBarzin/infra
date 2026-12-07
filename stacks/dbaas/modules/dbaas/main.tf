# DB as a service. Installs MySQL operator
variable "tls_secret_name" {}
variable "tier" { type = string }
# The secret inputs are ephemeral (ADR-0046): they reach only provisioners,
# so the state holds none of them. A trigger cannot see a change to one; each
# null_resource that uses one has a version trigger to bump instead.
variable "dbaas_root_password" {
  type      = string
  ephemeral = true
}
variable "cluster_master_service" {
  default = "mysql"
}
variable "prod" {
  default = false
  type    = bool
}
variable "nfs_server" { type = string }
variable "kube_config_path" {
  type      = string
  sensitive = true
}

# MySQL static application users (not rotated by Vault DB engine; baked into
# each app's config). Codified here so future MySQL rebuilds cannot silently
# drop them.
variable "mysql_forgejo_password" {
  type      = string
  ephemeral = true
}
variable "mysql_roundcubemail_password" {
  type      = string
  ephemeral = true
}
# FreshRSS keeps this one in data/config.php on its PVC.
variable "mysql_freshrss_password" {
  type      = string
  ephemeral = true
}

resource "kubernetes_namespace" "dbaas" {
  metadata {
    name = "dbaas"
    labels = {
      tier                               = var.tier
      "resource-governance/custom-quota" = "true"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# The dbaas LimitRange (tier-defaults) is OWNED BY KYVERNO — do not re-add a
# TF copy. The old TF override existed to raise the tier-1-cluster max above
# 4Gi for MySQL, but generate-limitrange-by-tier now generates max=8Gi itself
# and runs synchronize=true, so the TF copy only fought the policy over
# defaultRequest.cpu (50m vs 100m) on every apply (issue #68 churn). Removed
# from config + state 2026-07-09 (state rm, live object untouched).

resource "kubernetes_resource_quota" "dbaas" {
  metadata {
    name      = "dbaas-quota"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"    = "8"
      "requests.memory" = "40Gi"
      "limits.memory"   = "40Gi"
      pods              = "30"
    }
  }
}

#### MYSQL — Standalone (migration target)
#
# Standalone MySQL without Group Replication. Eliminates ~95 GB/day of GR
# write overhead (binlog, relay log, XCom cache). The 20 tenant databases held
# ~35 MB when this was written; they hold 7,830 MB across 692 tables as of
# 2026-09-04, which is worth knowing before quoting any dump-and-restore
# window from the old number.
# Binary logging disabled entirely (skip-log-bin) since no replication needed.
# Uses official mysql:8.4 image (Bitnami images deprecated by Broadcom Aug 2025).

resource "kubernetes_config_map" "mysql_standalone_cnf" {
  metadata {
    name      = "mysql-standalone-cnf"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  data = {
    "standalone.cnf" = <<-EOT
      [mysqld]
      skip-name-resolve
      mysql-native-password=ON
      skip-log-bin
      max_connections=80
      innodb_log_buffer_size=16777216
      innodb_flush_log_at_trx_commit=2
      # 2000/4000 (was 100/200) — code-963q 2026-09-04. The 8.4.9 DD-upgrade
      # stall of 2026-05-18 was diagnosed as flush starvation, and the wipe +
      # reinit plan was built to route around it rather than test it. These
      # are the pre-flight values that plan names, and they are the right
      # steady-state values regardless of whether the upgrade ever happens:
      # 100 is half MySQL's own default of 200 and roughly 20x too low for
      # storage that answers a write in 0.50 ms.
      # Measured before the change, 26.6 days of uptime:
      #   Innodb_buffer_pool_wait_free = 46,458 (1,746/day) — every one of
      #   those is a query thread stalled waiting for the page cleaner to
      #   produce a free page. On a cleaner that keeps up this counter is 0.
      #   Steady-state flush rate 30.6 pages/s, but dirty-page bursts of
      #   23,461 pages drained in under 20 s, i.e. ~1,173 pages/s — the server
      #   already blows through io_capacity=100 whenever a checkpoint gets
      #   urgent. The low ceiling does not reduce the work, it just defers it
      #   into emergency flushing.
      innodb_io_capacity=2000
      innodb_io_capacity_max=4000
      innodb_redo_log_capacity=1073741824
      innodb_buffer_pool_size=2147483648
      # DETECT_ONLY: stop writing full page content to the doublewrite buffer
      # (~halves page-flush writes on the IOPS-bound sdc) while keeping torn-page
      # DETECTION; recovery is restore-from-backup. OK with BBU+UPS+daily
      # mysqldump. Dynamic (no restart). code-oflt 2026-06-30.
      innodb_doublewrite=DETECT_ONLY
      # 0, not 1 (2026-08-16). Neighbour flushing drags every contiguous dirty
      # page in the extent along with the one being flushed, betting that the
      # resulting sequential write is cheaper than the extra pages. That bet
      # does not pay here: writes to sdc land in the PERC H730's write-back
      # cache (measured 0.50 ms/write, faster than a 7200 rpm spindle can
      # physically do), which already coalesces and reorders, and sdc sits
      # under an LVM thin pool, so "contiguous" at the filesystem layer is not
      # contiguous on the platter anyway. Measured before the change: 3.88M
      # page writes/day against only ~880k row writes — 4.4x amplification —
      # for 64.9 GB/day, of which 62 GB was page flushing (Innodb_data_written
      # over Uptime). Dynamic, no restart. Also note MySQL's own default is 0;
      # the 1 here was a deliberate HDD-era choice, not an inherited default.
      innodb_flush_neighbors=0
      innodb_lru_scan_depth=256
      # 4 (was 1) — code-963q 2026-09-04, same change as innodb_io_capacity
      # above. One cleaner thread serialises every LRU and flush-list pass for
      # the whole 2 GiB pool. NOT dynamic: this one needs a pod restart, which
      # is why the two knobs landed together.
      #
      # THE SERVER RUNS 2, NOT 4, AND SAYS NOTHING ABOUT IT. MySQL clamps
      # innodb_page_cleaners to innodb_buffer_pool_instances, which is 2 here
      # because the pool is 2 GiB and instances are auto-sized at 1 GiB each.
      # Verified on the live server after the 2026-09-04 restart:
      #   @@innodb_page_cleaners = 2, @@innodb_buffer_pool_instances = 2
      # and no warning in the error log. The 4 is left in place deliberately:
      # it is the value we want, and it takes effect on its own if the pool
      # ever grows. Getting 4 cleaners today would mean setting
      # innodb_buffer_pool_instances=4 as well, which costs another restart of
      # every MySQL tenant, so it waits for the next restart rather than
      # earning one of its own.
      innodb_page_cleaners=4
      innodb_adaptive_flushing_lwm=10
      innodb_max_dirty_pages_pct=90
      innodb_max_dirty_pages_pct_lwm=10
      # 8 MiB (was the 256 KiB default) — 2026-10-15. One Nextcloud query, the
      # iOS app's media timeline (oc_filecache image/video rows ORDER BY
      # mtime+0 DESC LIMIT 1000 across the NFS external storages), caused
      # 71,735 of the server's 71,756 sort merge passes in 10 days of uptime.
      # It sorts ~780k rows of ~19 KB each, and with a 256 KiB buffer it wrote
      # 3,443 MB of temp files to /tmp per call (on node3's root disk, i.e.
      # sdc), ~40 GB/day. Measured on the live server, same query and data:
      #   256 KiB: 3,443 MB written, 31-41 s
      #   8 MiB:   1,828 MB written, 20 s
      #   16-32 MiB: 1,828 MB written, 19-24 s (no further gain)
      # The 1,828 MB floor is a single pass over the sorted rows. The
      # optimizer trace reports the top-N priority queue as "not applicable"
      # for this join, so no buffer size removes the spill entirely; only
      # fewer calls or a narrower search scope would. MySQL allocates the
      # buffer incrementally per sort, so small sorts do not pay for it.
      # Dynamic (no restart).
      sort_buffer_size=8388608
    EOT
  }
}

resource "kubernetes_stateful_set_v1" "mysql_standalone" {
  metadata {
    name      = "mysql-standalone"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
    labels = {
      "app.kubernetes.io/name"      = "mysql"
      "app.kubernetes.io/instance"  = "mysql-standalone"
      "app.kubernetes.io/component" = "primary"
      # Declared because the sync-tier-label-from-namespace Kyverno policy
      # stamps it live; without it every apply strips the label and the
      # policy re-adds it (perma-drift that fed provider identity bugs).
      tier = var.tier
    }
    # The MySQL version is the image pin below. Renovate proposes 8.4.x
    # patch and minor bumps through the CI rails and holds majors
    # (renovate.json5). Keel no longer manages it, so the former
    # keel.sh/policy = "never" opt-out annotation is gone.
  }
  spec {
    service_name = "mysql-standalone"
    # 0 since 2026-10-19: the rollback copy is stopped, its PVC
    # data-mysql-standalone-0 is kept. The nightly 26.7 mysqldump was
    # restore-tested first (docs/runbooks/mysql-major-upgrade.md). To bring
    # it back, set 1 and apply dbaas: the pod reattaches the PVC and starts
    # with super_read_only=ON from its persisted config.
    replicas = 0

    selector {
      match_labels = {
        "app.kubernetes.io/instance"  = "mysql-standalone"
        "app.kubernetes.io/component" = "primary"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"      = "mysql"
          "app.kubernetes.io/instance"  = "mysql-standalone"
          "app.kubernetes.io/component" = "primary"
        }
      }
      spec {
        # 90s (was default 30) so InnoDB fast-shutdown finishes cleanly on a
        # node/host shutdown instead of self-SIGKILLing -> InnoDB crash recovery
        # on boot (2026-07-19 shutdown tuning; complements the startup_probe).
        termination_grace_period_seconds = 90

        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "nvidia.com/gpu.present"
                  operator = "NotIn"
                  values   = ["true"]
                }
              }
            }
          }
        }

        container {
          name = "mysql"
          # Pinned to mysql:8.4.8. Read this before bumping it.
          #
          # 2026-05-18: an automatic bump to 8.4.9 stalled in the in-server
          # data-dictionary upgrade (80408 -> 80409): about 24s of writes, then
          # no progress and no CPU. Recovery took ~25 min of full MySQL
          # downtime, with Forgejo, the registry and 7 apps down behind it
          # (code-eme8 outage, code-k40p recovery).
          #
          # 2026-09-04 rehearsal (bead code-963q, memory #2237) disproved the
          # low-IO-settings theory: a throwaway copy on the same storage class,
          # restored to 692 tables / 7,584 MB with row counts matching prod,
          # upgraded in place 8.4.8 -> 8.4.9 in 33.7s at the original settings,
          # 8.4.9 -> 8.4.11 in 10.3s, and 8.4.8 -> 8.4.11 in one hop in 6.9s.
          # An in-place image bump worked on that copy, so the wipe + re-init
          # path in docs/plans/2026-05-19-mysql-8.4.9-upgrade-{design,plan}.md
          # is no longer the planned route. Causes of the May stall that are still untested: client
          # load (20 apps reconnecting, none in the rehearsal), repeated
          # liveness kills mid-upgrade (the startup_probe added 2026-07-19 now
          # gives 5 min before liveness arms), and MySQL Bug #117983 (memory
          # growth when upgrading with thousands of tables; limit was 4Gi in
          # May, 6Gi now).
          #
          # To bump: take a fresh dump first (mysql-backup CronJob), then
          # change the tag. Restore path: docs/runbooks/restore-mysql.md.
          #
          # Since 2026-10-15 this instance is the ROLLBACK COPY for the move to
          # MySQL 26.7 (mysql_v26 below). It runs with super_read_only=ON,
          # persisted in its datadir (mysqld-auto.cnf), holds the data as of
          # the cutover, and no Service sends consumers to it. Keep it on
          # 8.4.8: do not bump it. Rollback: docs/runbooks/mysql-major-upgrade.md.
          image = "mysql:8.4.8"

          port {
            container_port = 3306
            name           = "mysql"
          }

          env {
            name = "MYSQL_ROOT_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["cluster-secret"].manifest.spec.target.name
                key  = "ROOT_PASSWORD"
              }
            }
          }

          resources {
            requests = {
              cpu    = "250m"
              memory = "4Gi"
            }
            # 6Gi (was 4Gi) — code-oflt 2026-06-30: headroom for the 2Gi InnoDB
            # buffer pool (was 1Gi); the pod was already at ~3.7Gi/4Gi (near OOM).
            limits = {
              memory = "6Gi"
            }
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/lib/mysql"
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/mysql/conf.d"
            read_only  = true
          }

          # startup_probe gates liveness/readiness until MySQL first answers.
          # Without it, after an UNCLEAN stop (power-loss reboot) InnoDB crash
          # recovery can exceed the liveness budget (30s + 3*10s ~= 60s) and the
          # kubelet SIGKILLs mysqld mid-recovery (exit 137) -> restart -> recovery
          # restarts -> crashloop. 30*10s = 5min budget covers recovery for this
          # DB's size; liveness only arms after the first successful ping.
          # (reboot self-heal, 2026-07-19; code-avx0 sibling for InnoDB recovery)
          startup_probe {
            exec {
              command = ["mysqladmin", "ping", "-h", "localhost"]
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 30
          }

          liveness_probe {
            exec {
              command = ["mysqladmin", "ping", "-h", "localhost"]
            }
            initial_delay_seconds = 30
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          readiness_probe {
            exec {
              command = ["mysqladmin", "ping", "-h", "localhost"]
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 3
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.mysql_standalone_cnf.metadata[0].name
          }
        }
      }
    }

    volume_claim_template {
      metadata {
        name = "data"
        annotations = {
          "resize.topolvm.io/threshold"     = "10%"
          "resize.topolvm.io/increase"      = "100%"
          "resize.topolvm.io/storage_limit" = "50Gi"
        }
      }
      spec {
        access_modes       = ["ReadWriteOnce"]
        storage_class_name = "proxmox-lvm-encrypted"
        resources {
          requests = {
            storage = "5Gi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      # StatefulSet volumeClaimTemplates are immutable post-creation, and the
      # pvc-autoresizer rewrites their annotations on the live object
      # (storage_limit/threshold), so TF's desired VCT can never apply and a
      # broad `dbaas` apply errors out. The autoresizer owns PVC sizing; ignore
      # the VCT so other STS changes (e.g. resources) apply cleanly. (code-oflt 2026-06-30)
      spec[0].volume_claim_template,
    ]
  }
}

# Compatibility service: mysql.dbaas.svc.cluster.local:3306
# Every MySQL consumer (apps, Vault's database engine, mysqld-exporter,
# phpMyAdmin, the backup CronJobs) connects through this Service, so
# local.mysql_active below is the single cutover switch between the two
# instances.
resource "kubernetes_service" "mysql" {
  metadata {
    name      = var.cluster_master_service
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  spec {
    selector = {
      "app.kubernetes.io/instance"  = local.mysql_active
      "app.kubernetes.io/component" = "primary"
    }
    port {
      port        = 3306
      target_port = 3306
    }
  }

  depends_on = [kubernetes_stateful_set_v1.mysql_standalone, kubernetes_stateful_set_v1.mysql_v26]
}

#### MYSQL 26.x (blue-green target, 2026-10-15)
#
# Viktor approved moving past the 8.4 LTS to the newest MySQL line, which is
# the year-numbered innovation release 26.7.0. Oracle documents no in-place
# path from 8.4 straight to 26.x (8.4 -> 9.7 LTS -> 26.x), and innovation
# releases cannot be downgraded in place, so the move is blue-green: a fresh
# 26.7 instance with its own PVC, loaded from a per-database mysqldump of
# mysql-standalone, with the `mysql` Service switched over in one place
# (local.mysql_active). mysql-standalone stays running, pinned to 8.4.8 and
# set to super_read_only (SET PERSIST, so it survives restarts), as the
# rollback copy. Rollback steps: docs/runbooks/mysql-major-upgrade.md.
#
# Config is the mysql-standalone file minus `mysql-native-password=ON`: the
# mysql_native_password plugin was removed in 9.0 and the option would stop
# the server from starting. Every account already uses caching_sha2_password.
locals {
  mysql_active = "mysql-v26"
}

resource "kubernetes_config_map" "mysql_v26_cnf" {
  metadata {
    name      = "mysql-v26-cnf"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  data = {
    "standalone.cnf" = replace(kubernetes_config_map.mysql_standalone_cnf.data["standalone.cnf"], "mysql-native-password=ON\n", "")
  }
}

resource "kubernetes_stateful_set_v1" "mysql_v26" {
  metadata {
    name      = "mysql-v26"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
    labels = {
      "app.kubernetes.io/name"      = "mysql"
      "app.kubernetes.io/instance"  = "mysql-v26"
      "app.kubernetes.io/component" = "primary"
      tier                          = var.tier
    }
  }
  spec {
    service_name = "mysql-v26"
    replicas     = 1

    selector {
      match_labels = {
        "app.kubernetes.io/instance"  = "mysql-v26"
        "app.kubernetes.io/component" = "primary"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"      = "mysql"
          "app.kubernetes.io/instance"  = "mysql-v26"
          "app.kubernetes.io/component" = "primary"
        }
      }
      spec {
        termination_grace_period_seconds = 90

        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "nvidia.com/gpu.present"
                  operator = "NotIn"
                  values   = ["true"]
                }
              }
            }
          }
        }

        container {
          name = "mysql"
          # Exact pin. 26.x innovation releases upgrade in place within the
          # series and to the next LTS; they cannot be downgraded in place.
          # Take a dump before every bump.
          image = "docker.io/library/mysql:26.10.0"

          port {
            container_port = 3306
            name           = "mysql"
          }

          env {
            name = "MYSQL_ROOT_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["cluster-secret"].manifest.spec.target.name
                key  = "ROOT_PASSWORD"
              }
            }
          }

          resources {
            requests = {
              cpu    = "250m"
              memory = "4Gi"
            }
            limits = {
              memory = "6Gi"
            }
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/lib/mysql"
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/mysql/conf.d"
            read_only  = true
          }

          startup_probe {
            exec {
              command = ["mysqladmin", "ping", "-h", "localhost"]
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 30
          }

          liveness_probe {
            exec {
              command = ["mysqladmin", "ping", "-h", "localhost"]
            }
            initial_delay_seconds = 30
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          readiness_probe {
            exec {
              command = ["mysqladmin", "ping", "-h", "localhost"]
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 3
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.mysql_v26_cnf.metadata[0].name
          }
        }
      }
    }

    volume_claim_template {
      metadata {
        name = "data"
        annotations = {
          "resize.topolvm.io/threshold"     = "10%"
          "resize.topolvm.io/increase"      = "100%"
          "resize.topolvm.io/storage_limit" = "60Gi"
        }
      }
      spec {
        access_modes = ["ReadWriteOnce"]
        # SAS pool since 2026-11-03 (database engines live there); the live PVC
        # was moved by copy + rebind. The VCT is in ignore_changes below.
        storage_class_name = "proxmox-lvm-encrypted-sas"
        resources {
          requests = {
            storage = "30Gi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      # Same reason as mysql_standalone: the pvc-autoresizer owns PVC sizing
      # and the VCT is immutable.
      spec[0].volume_claim_template,
    ]
  }
}

# Direct address of the 26.x instance (mysql-v26.dbaas.svc.cluster.local),
# used for the load and the checks before cutover. Consumers use `mysql`.
resource "kubernetes_service" "mysql_v26" {
  metadata {
    name      = "mysql-v26"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  spec {
    selector = {
      "app.kubernetes.io/instance"  = "mysql-v26"
      "app.kubernetes.io/component" = "primary"
    }
    port {
      port        = 3306
      target_port = 3306
    }
  }
}

# MySQL static application users — not rotated by Vault DB engine.
# Each app stores its password in its own config (forgejo app.ini, roundcube
# ROUNDCUBEMAIL_DB_PASSWORD env). During the 2026-04-16 InnoDB Cluster →
# standalone migration these users were accidentally dropped and recreated with
# mismatched passwords; this block codifies them so a future rebuild cannot
# silently break the apps.
#
# Pattern matches `null_resource.pg_terraform_state_db` below (local-exec into
# the DB pod). The provisioner runs CREATE IF NOT EXISTS + ALTER USER. The
# passwords are ephemeral, so no trigger sees a change in Vault: after
# changing one, bump its password_version and apply, and the provisioner sets
# the new password. The user/database triggers re-run if identifiers change.
locals {
  mysql_static_users = {
    forgejo = {
      database         = "forgejo"
      password_version = 1
    }
    roundcubemail = {
      database         = "roundcubemail"
      password_version = 1
    }
    # The freshrss user was missing on mysql-standalone and therefore on
    # mysql-v26 too; FreshRSS feed refresh had failed with error 1045 since
    # 2026-07-07 while the freshrss schema and its data stayed intact.
    freshrss = {
      database         = "freshrss"
      password_version = 1
    }
  }
  # Ephemeral, so it cannot sit in the for_each map above.
  mysql_static_passwords = {
    forgejo       = var.mysql_forgejo_password
    roundcubemail = var.mysql_roundcubemail_password
    freshrss      = var.mysql_freshrss_password
  }
}

resource "null_resource" "mysql_static_user" {
  for_each = local.mysql_static_users

  depends_on = [kubernetes_stateful_set_v1.mysql_standalone, kubernetes_stateful_set_v1.mysql_v26]

  triggers = {
    username         = each.key
    database         = each.value.database
    password_version = each.value.password_version
    instance         = local.mysql_active
  }

  provisioner "local-exec" {
    command = <<EOT
kubectl --kubeconfig ${var.kube_config_path} exec -i -n dbaas ${local.mysql_active}-0 -c mysql -- sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD"' <<'SQL'
CREATE DATABASE IF NOT EXISTS `${each.value.database}`;
CREATE USER IF NOT EXISTS '${each.key}'@'%' IDENTIFIED WITH caching_sha2_password BY '${local.mysql_static_passwords[each.key]}';
ALTER USER '${each.key}'@'%' IDENTIFIED WITH caching_sha2_password BY '${local.mysql_static_passwords[each.key]}';
GRANT ALL PRIVILEGES ON `${each.value.database}`.* TO '${each.key}'@'%';
FLUSH PRIVILEGES;
SQL
EOT
  }
}

# =============================================================================
# mysqld_exporter for mysql-standalone
# =============================================================================
# Prometheus metrics for MySQL (mysql_up, status and InnoDB counters), so the
# DB checks and the MySQLNotServing alert have a signal that reads MySQL itself
# rather than pod readiness (software-currency design, Groundwork). A separate
# Deployment rather than a sidecar, so adding or upgrading it never restarts
# mysqld.
#
# The `exporter` user is read-only: PROCESS and REPLICATION CLIENT for status,
# and SELECT on performance_schema only, so it cannot read application data.
# The upstream README suggests SELECT ON *.*; the default collectors
# (global_status, global_variables, innodb_cmp/cmpmem, slave_status) work with
# this narrower grant (checked on a scratch mysql:8.4.8 pod, 2026-10-10).
#
# The password is derived from the root password rather than generated, so the
# stack needs no new provider and no new Vault key. sha256 is one-way, so the
# exporter credential does not reveal the root password. The Secret
# mysqld-exporter is an ExternalSecret that computes the same value
# (external_secrets.tf). Bump mysql_exporter_version to rotate the exporter
# password on its own (v1 was in classically encrypted SOPS state, rotated
# 2026-12-06). The root password is ephemeral, so after changing it in Vault,
# bump password_version below too.
locals {
  mysql_exporter_user     = "exporter"
  mysql_exporter_version  = "v2"
  mysql_exporter_password = substr(sha256("mysqld-exporter/${local.mysql_exporter_version}/${var.dbaas_root_password}"), 0, 32)
}

resource "null_resource" "mysql_exporter_user" {
  depends_on = [kubernetes_stateful_set_v1.mysql_standalone, kubernetes_stateful_set_v1.mysql_v26]

  triggers = {
    username         = local.mysql_exporter_user
    exporter_version = local.mysql_exporter_version
    password_version = 1
    instance         = local.mysql_active
    grants           = "PROCESS,REPLICATION CLIENT;performance_schema.SELECT;max3"
  }

  provisioner "local-exec" {
    command = <<EOT
kubectl --kubeconfig ${var.kube_config_path} exec -i -n dbaas ${local.mysql_active}-0 -c mysql -- sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD"' <<'SQL'
CREATE USER IF NOT EXISTS '${local.mysql_exporter_user}'@'%' IDENTIFIED WITH caching_sha2_password BY '${local.mysql_exporter_password}' WITH MAX_USER_CONNECTIONS 3;
ALTER USER '${local.mysql_exporter_user}'@'%' IDENTIFIED WITH caching_sha2_password BY '${local.mysql_exporter_password}' WITH MAX_USER_CONNECTIONS 3;
GRANT PROCESS, REPLICATION CLIENT ON *.* TO '${local.mysql_exporter_user}'@'%';
GRANT SELECT ON performance_schema.* TO '${local.mysql_exporter_user}'@'%';
FLUSH PRIVILEGES;
SQL
EOT
  }
}

# verify_probe: the login the MySQL verify Job uses (stacks/dbaas/verify.sh,
# docs/runbooks/verify-jobs.md). ALL on its own `verify_probe` schema only,
# where the check writes, reads back and drops a table; nothing else. The
# password is owned by Vault (static role `mysql-verify-probe`, stacks/vault),
# so this only creates the user and never resets the password.
resource "null_resource" "mysql_verify_probe_user" {
  depends_on = [kubernetes_stateful_set_v1.mysql_standalone, kubernetes_stateful_set_v1.mysql_v26]

  triggers = {
    username = "verify_probe"
    grants   = "verify_probe.ALL;max3"
    instance = local.mysql_active
  }

  provisioner "local-exec" {
    command = <<EOT
kubectl --kubeconfig ${var.kube_config_path} exec -i -n dbaas ${local.mysql_active}-0 -c mysql -- sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD"' <<'SQL'
CREATE DATABASE IF NOT EXISTS `verify_probe`;
CREATE USER IF NOT EXISTS 'verify_probe'@'%' IDENTIFIED WITH caching_sha2_password BY 'changeme-vault-will-rotate' WITH MAX_USER_CONNECTIONS 3;
ALTER USER 'verify_probe'@'%' WITH MAX_USER_CONNECTIONS 3;
GRANT ALL PRIVILEGES ON `verify_probe`.* TO 'verify_probe'@'%';
FLUSH PRIVILEGES;
SQL
EOT
  }
}

resource "kubernetes_deployment" "mysqld_exporter" {
  metadata {
    name      = "mysqld-exporter"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
    labels = {
      app  = "mysqld-exporter"
      tier = var.tier
      # ADR-0014 service identity: dbaas holds several workloads, so the
      # namespace alone cannot attribute Goldmane flows.
      "service-identity" = "mysqld-exporter"
    }
    annotations = {
      # Restart on a password change (the Secret above changes with the root
      # password).
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "mysqld-exporter"
      }
    }
    template {
      metadata {
        labels = {
          app                = "mysqld-exporter"
          "service-identity" = "mysqld-exporter"
        }
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9104"
          "prometheus.io/path"   = "/metrics"
        }
      }
      spec {
        container {
          name  = "mysqld-exporter"
          image = "docker.io/prom/mysqld-exporter:v0.21.0"
          args = [
            "--mysqld.address=${var.cluster_master_service}.dbaas.svc.cluster.local:3306",
            "--mysqld.username=${local.mysql_exporter_user}",
          ]
          env {
            name = "MYSQLD_EXPORTER_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["mysqld-exporter"].manifest.spec.target.name
                key  = "MYSQLD_EXPORTER_PASSWORD"
              }
            }
          }
          port {
            name           = "metrics"
            container_port = 9104
          }
          # /metrics answers 200 with mysql_up=0 while MySQL is down, which is
          # the signal we want to keep, so the probes check the exporter
          # process only.
          liveness_probe {
            http_get {
              path = "/"
              port = 9104
            }
            period_seconds    = 30
            timeout_seconds   = 5
            failure_threshold = 3
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 9104
            }
            period_seconds = 30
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
      }
    }
  }
  depends_on = [null_resource.mysql_exporter_user]
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

module "nfs_mysql_backup_host" {
  source     = "../../../../modules/kubernetes/nfs_volume"
  name       = "dbaas-mysql-backup-host"
  namespace  = kubernetes_namespace.dbaas.metadata[0].name
  nfs_server = "192.168.1.127"
  nfs_path   = "/srv/nfs/mysql-backup"
}

resource "kubernetes_persistent_volume_claim" "pgadmin_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "dbaas-pgadmin-encrypted"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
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

module "nfs_postgresql_backup_host" {
  source     = "../../../../modules/kubernetes/nfs_volume"
  name       = "dbaas-postgresql-backup-host"
  namespace  = kubernetes_namespace.dbaas.metadata[0].name
  nfs_server = "192.168.1.127"
  nfs_path   = "/srv/nfs/postgresql-backup"
}

resource "kubernetes_cron_job_v1" "mysql-backup" {
  metadata {
    name      = "mysql-backup"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "daily" means every night.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "daily"
    }
  }
  spec {
    concurrency_policy        = "Replace"
    failed_jobs_history_limit = 5
    schedule                  = "30 0 * * *"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend = true
    # schedule                      = "* * * * *"
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 10
    job_template {
      metadata {}
      spec {
        backoff_limit              = 3
        ttl_seconds_after_finished = 10
        template {
          metadata {}
          spec {
            container {
              name  = "mysql-backup"
              image = "docker.io/library/mysql:26.10.0"
              env {
                name = "MYSQL_PWD"
                value_from {
                  secret_key_ref {
                    name = "cluster-secret"
                    key  = "ROOT_PASSWORD"
                  }
                }
              }
              command = ["/bin/bash", "-c", <<-EOT
                set -euxo pipefail
                _t0=$(date +%s)
                _rb0=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb0=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)

                export now=$(date +"%Y_%m_%d_%H_%M")
                # One pass since 2026-11-03: users and grants, then one dump per
                # database. This job used to run mysqldump --all-databases here and
                # a separate mysql-backup-per-db job dumped every database again at
                # 00:45, so each database was read twice a night on the IOPS-bound
                # sdc. Per-database files keep their old paths
                # (/backup/per-db/<db>/dump_<ts>.sql.gz). --routines --events are
                # new: neither old dump captured stored routines or events.
                # xtrace off from here: SHOW CREATE USER output carries hashes.
                set +x
                H=mysql.dbaas.svc.cluster.local
                mysql -u root --host $H -N -e "SELECT CONCAT(QUOTE(user),'@',QUOTE(host)) FROM mysql.user WHERE user NOT IN ('mysql.sys','mysql.session','mysql.infoschema') ORDER BY user, host;" \
                  | while read -r u; do
                      mysql -u root --host $H -N -e "SHOW CREATE USER $u" | sed 's/$/;/'
                      mysql -u root --host $H -N -e "SHOW GRANTS FOR $u" | sed 's/$/;/'
                    done | gzip -9 > /backup/grants_$now.sql.gz
                dbs=$(mysql -u root --host $H -N -e \
                  "SELECT schema_name FROM information_schema.schemata WHERE schema_name NOT IN ('mysql','information_schema','performance_schema','sys','mysql_innodb_cluster_metadata');")
                total=0; ok=0; failed=0
                for db in $dbs; do
                  total=$((total + 1))
                  mkdir -p "/backup/per-db/$db"
                  if mysqldump -u root --host $H --single-transaction --set-gtid-purged=OFF --routines --events "$db" | gzip -9 > "/backup/per-db/$db/dump_$now.sql.gz"; then
                    ok=$((ok + 1)); echo "  $db OK $(( $(stat -c%s "/backup/per-db/$db/dump_$now.sql.gz") / 1024 )) KiB"
                  else
                    failed=$((failed + 1)); echo "  $db FAILED"; rm -f "/backup/per-db/$db/dump_$now.sql.gz"
                  fi
                done

                # Rotate — 14 day retention. Top-level dump_*.sql.gz are the old
                # full dumps, which stop being written on 2026-11-03 and age out.
                cd /backup
                find . -maxdepth 1 -name "grants_*.sql.gz" -type f -mtime +14 -delete
                find . -maxdepth 1 -name "dump_*.sql.gz" -type f -mtime +14 -delete
                find . -maxdepth 1 -name "dump_*.sql" -type f -mtime +14 -delete
                find /backup/per-db -name "dump_*.sql.gz" -type f -mtime +14 -delete

                _dur=$(($(date +%s) - _t0))
                _rb1=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb1=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                echo "=== Backup Summary ==="
                echo "databases: $total (ok: $ok, failed: $failed)"
                echo "duration: $${_dur}s"
                _out_bytes=$(du -cb /backup/grants_$now.sql.gz /backup/per-db/*/dump_$now.sql.gz 2>/dev/null | tail -1 | cut -f1)
                if [ "$failed" -gt 0 ] || [ "$total" -eq 0 ]; then
                  echo "per-database dump failures: $failed of $total"; exit 1
                fi

                curl -sf --data-binary @- "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/mysql-backup" <<PGEOF || true
                backup_duration_seconds $${_dur}
                backup_read_bytes $(( _rb1 - _rb0 ))
                backup_written_bytes $(( _wb1 - _wb0 ))
                backup_output_bytes $${_out_bytes}
                backup_databases_total $total
                backup_databases_ok $ok
                backup_databases_failed $failed
                backup_last_success_timestamp $(date +%s)
                PGEOF
              EOT
              ]
              # To restore: grants_<ts>.sql.gz first, then each per-database dump
              # (docs/agents/storage-backup.md, docs/agents/databases.md).
              volume_mount {
                name       = "mysql-backup"
                mount_path = "/backup"
              }
            }
            volume {
              name = "mysql-backup"
              persistent_volume_claim {
                claim_name = module.nfs_mysql_backup_host.claim_name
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

# resource "kubernetes_persistent_volume" "mysql" {
#   metadata {
#     name = "mysql-pv"
#   }
#   spec {
#     capacity = {
#       "storage" = "10Gi"
#     }
#     access_modes = ["ReadWriteOnce"]
#     persistent_volume_source {
#       iscsi {
#         target_portal = "iscsi.viktorbarzin.lan:3260"
#         iqn           = "iqn.2020-12.lan.viktorbarzin:storage:dbaas:mysql"
#         lun           = 0
#         fs_type       = "ext4"
#       }
#     }
#   }
# }


# resource "helm_release" "mysql" {
#  namespace = kubernetes_namespace.dbaas.metadata[0].name
#   create_namespace = false
#   name             = "mysql"

#   repository = "https://presslabs.github.io/charts"
#   chart      = "mysql-operator"
#   # version    = "v0.5.0-rc.3"

#   values = [templatefile("${path.module}/mysql_chart_values.yaml", { secretName = var.tls_secret_name })]
#   atomic = true

#   depends_on = [kubernetes_namespace.dbaas]
# }

# # resource "helm_release" "mysql" {
# #  namespace = kubernetes_namespace.dbaas.metadata[0].name
# #   create_namespace = false
# #   name             = "mysql-operator"

# #   repository = "https://mysql.github.io/mysql-operator/"
# #   chart      = "mysql-operator"
# #   atomic     = true
# #   depends_on = [kubernetes_namespace.dbaas]
# # }

# # resource "helm_release" "innodb-cluster" {
# #  namespace = kubernetes_namespace.dbaas.metadata[0].name
# #   create_namespace = false
# #   name             = var.cluster_master_service

# #   repository = "https://mysql.github.io/mysql-operator/"
# #   chart      = "mysql-innodbcluster"
# #   atomic     = true
# #   depends_on = [kubernetes_namespace.dbaas]
# #   values     = [templatefile("${path.module}/chart_values.tpl", { root_password = var.dbaas_root_password })]
# # }

# resource "kubernetes_persistent_volume" "mysql-operator" {
#   metadata {
#     name = "mysql-operator-pv"
#   }
#   spec {
#     capacity = {
#       "storage" = "1Gi"
#     }
#     access_modes = ["ReadWriteOnce"]
#     persistent_volume_source {
#       iscsi {
#         target_portal = "iscsi.viktorbarzin.lan:3260"
#         iqn           = "iqn.2020-12.lan.viktorbarzin:storage:dbaas:operator"
#         lun           = 0
#         fs_type       = "ext4"
#       }
#     }
#   }
# }

# resource "kubernetes_ingress_v1" "dbaas" {
#   metadata {
#     name      = "orchestrator-ingress"
#    namespace = kubernetes_namespace.dbaas.metadata[0].name
#     annotations = {
#       "kubernetes.io/ingress.class"                        = "nginx"
#       "nginx.ingress.kubernetes.io/auth-tls-verify-client" = "on"
#       "nginx.ingress.kubernetes.io/auth-tls-secret"        = "default/ca-secret"
#     }
#   }

#   spec {
#     tls {
#       hosts       = ["db.viktorbarzin.me"]
#       secret_name = var.tls_secret_name
#     }
#     rule {
#       host = "db.viktorbarzin.me"
#       http {
#         path {
#           path = "/"
#           backend {
#             service {
#               name = "mysql-mysql-operator"
#               port {
#                 number = 80
#               }
#             }
#           }
#         }
#       }
#     }
#   }
# }


# PHPMyAdmin instance
# PHP2Shell (CVE-2026-109618, CVE-2026-109619) interim mitigation, 2026-10-21.
# Turns off the exploit paths the PHP advisory confirmed. It is not the
# fix: that is an image on PHP 8.5.12 / 8.4.27 / 8.3.36 / 8.2.35 or later, and
# this ConfigMap can go once the pinned image ships one.
resource "kubernetes_config_map" "php2shell_mitigation" {
  metadata {
    name      = "php2shell-mitigation"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  data = {
    "zz-php2shell.ini" = <<-EOT
      session.upload_progress.enabled = 0
    EOT
  }
}

resource "kubernetes_deployment" "phpmyadmin" {
  metadata {
    name      = "phpmyadmin"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
    labels = {
      "app" = "phpmyadmin"
      tier  = var.tier
      # ADR-0014 service identity: dbaas is a multi-Service namespace, so the
      # namespace alone can't attribute Goldmane flows. Value = the fronting
      # Service name (kubernetes_service.phpmyadmin is named "pma").
      "service-identity" = "pma"
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = "1"
    selector {
      match_labels = {
        "app" = "phpmyadmin"
      }
    }
    template {
      metadata {
        labels = {
          "app" = "phpmyadmin"
          # ADR-0014: Goldmane/Felix stamps POD labels onto flows, so the
          # disambiguating identity must live on the pod template (not just
          # the Deployment metadata above). Not in selector → no replace.
          "service-identity" = "pma"
        }
      }
      spec {
        container {
          name = "phpmyadmin"
          # Docker official image (library/phpmyadmin), built from the same
          # phpmyadmin/docker sources as phpmyadmin/phpmyadmin but rebuilt
          # on base-image updates; on 2026-10-19 the same 5.2.3 tag had been
          # rebuilt on 2026-10-14 while phpmyadmin/phpmyadmin:5.2.3 dated
          # from 2025-10-08.
          image = "phpmyadmin:5.2.3"
          volume_mount {
            name       = "php2shell-mitigation"
            mount_path = "/usr/local/etc/php/conf.d/zz-php2shell.ini"
            sub_path   = "zz-php2shell.ini"
            read_only  = true
          }
          port {
            container_port = 80
          }
          env {
            name  = "PMA_HOST"
            value = var.cluster_master_service
          }
          env {
            name  = "PMA_PORT"
            value = "3306"
          }
          env {
            name = "MYSQL_ROOT_PASSWORD"
            value_from {
              secret_key_ref {
                name = "cluster-secret"
                key  = "ROOT_PASSWORD"
              }
            }
          }
          env {
            name  = "UPLOAD_LIMIT"
            value = "300M"
          }
          resources {
            requests = {
              cpu    = "15m"
              memory = "100Mi"
            }
            limits = {
              memory = "100Mi"
            }
          }
        }
        volume {
          name = "php2shell-mitigation"
          config_map {
            name = kubernetes_config_map.php2shell_mitigation.metadata[0].name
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
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "phpmyadmin" {
  metadata {
    name      = "pma"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  spec {
    selector = {
      "app" = "phpmyadmin"
    }
    port {
      name = "web"
      port = 80
    }
  }
}
module "ingress" {
  source          = "../../../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.dbaas.metadata[0].name
  name            = "pma"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  extra_annotations = {
    "gethomepage.dev/description" = "MySQL admin UI (phpMyAdmin)"
    "gethomepage.dev/icon"        = "phpmyadmin.png"
    "gethomepage.dev/name"        = "phpMyAdmin"
  }
}


# resource "kubectl_manifest" "mysql-cluster" {
#   yaml_body  = <<-YAML
#     apiVersion: mysql.presslabs.org/v1alpha1
#     kind: MysqlCluster
#     metadata:
#       name: mysql-cluster
#      namespace = kubernetes_namespace.dbaas.metadata[0].name
#     spec:
#       mysqlVersion: "5.7"
#       replicas: 1
#       secretName: cluster-secret
#       mysqlConf:
#         # read_only: 0                          # mysql forms a single transaction for each sql statement, autocommit for each statement
#         # automatic_sp_privileges: "ON"         # automatically grants the EXECUTE and ALTER ROUTINE privileges to the creator of a stored routine
#         # auto_generate_certs: "ON"             # Auto Generation of Certificate
#         # auto_increment_increment: 1           # Auto Incrementing value from +1
#         # auto_increment_offset: 1              # Auto Increment Offset
#         # binlog-format: "STATEMENT"            # contains various options such ROW(SLOW,SAFE) STATEMENT(FAST,UNSAFE), MIXED(combination of both)
#         # wait_timeout: 31536000                # 28800 number of seconds the server waits for activity on a non-interactive connection before closing it, You might encounter MySQL server has gone away error, you then tweak this value acccordingly
#         # interactive_timeout: 28800            # The number of seconds the server waits for activity on an interactive connection before closing it.
#         # max_allowed_packet: "512M"            # Maximum size of MYSQL Network protocol packet that the server can create or read 4MB, 8MB, 16MB, 32MB
#         # max-binlog-size: 1073741824           # binary logs contains the events that describe database changes, this parameter describe size for the bin_log file.
#         # log_output: "TABLE"                   # Format in which the logout will be dumped
#         # master-info-repository: "TABLE"       # Format in which the master info will be dumped
#         # relay_log_info_repository: "TABLE"    # Format in which the relay info will be dumped
#       volumeSpec:
#         persistentVolumeClaim:
#           accessModes:
#           - ReadWriteOnce
#           resources:
#             requests:
#               storage: 10Gi
#   YAML
#   depends_on = [helm_release.mysql]
#   # manifest = {
#   #   apiVersion = "mysql.presslabs.org/v1alpha1"
#   #   kind       = "MysqlCluster"
#   #   metadata = {
#   #     name      = "mysql-cluster"
#   #    namespace = kubernetes_namespace.dbaas.metadata[0].name
#   #   }
#   #   spec = {
#   #     mysqlVersion = "5.7"
#   #     replicas     = 1
#   #     secretName   = "cluster-secret"
#   #     mysqlConf = {
#   #       read_only = 0
#   #     }
#   #     volumeSpec = {
#   #       persistentVolumeClaim = {
#   #         resources = {
#   #           requests = {
#   #             storage = "10Gi"
#   #           }
#   #         }
#   #       }
#   #     }
#   #   }
#   # }
# }


# For some unknwown reason not all CRDs are installed. Add them manually
# resource "kubectl_manifest" "mysql-user" {
#   yaml_body = <<-EOF
#     apiVersion: apiextensions.k8s.io/v1
#     kind: CustomResourceDefinition
#     metadata:
#       annotations:
#         controller-gen.kubebuilder.io/version: v0.5.0
#         helm.sh/hook: crd-install
#       name: mysqlusers.mysql.presslabs.org
#       labels:
#         app: mysql-operator
#     spec:
#       group: mysql.presslabs.org
#       names:
#         kind: MysqlUser
#         listKind: MysqlUserList
#         plural: mysqlusers
#         singular: mysqluser
#       scope:namespace = kubernetes_namespace.dbaas.metadata[0].name
#       versions:
#         - additionalPrinterColumns:
#             - description: The user status
#               jsonPath: .status.conditions[?(@.type == 'Ready')].status
#               name: Ready
#               type: string
#             - jsonPath: .spec.clusterRef.name
#               name: Cluster
#               type: string
#             - jsonPath: .spec.user
#               name: UserName
#               type: string
#             - jsonPath: .metadata.creationTimestamp
#               name: Age
#               type: date
#           name: v1alpha1
#           schema:
#             openAPIV3Schema:
#               description: MysqlUser is the Schema for the MySQL User API
#               properties:
#                 apiVersion:
#                   description: 'APIVersion defines the versioned schema of this representation of an object. Servers should convert recognized schemas to the latest internal value, and may reject unrecognized values. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#resources'
#                   type: string
#                 kind:
#                   description: 'Kind is a string value representing the REST resource this object represents. Servers may infer this from the endpoint the client submits requests to. Cannot be updated. In CamelCase. More info: https://git.k8s.io/community/contributors/devel/sig-architecture/api-conventions.md#types-kinds'
#                   type: string
#                 metadata:
#                   type: object
#                 spec:
#                   description: MysqlUserSpec defines the desired state of MysqlUserSpec
#                   properties:
#                     allowedHosts:
#                       description: AllowedHosts is the allowed host to connect from.
#                       items:
#                         type: string
#                       type: array
#                     clusterRef:
#                       description: ClusterRef represents a reference to the MySQL cluster. This field should be immutable.
#                       properties:
#                         name:
#                           description: 'Name of the referent. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names TODO: Add other useful fields. apiVersion, kind, uid?'
#                           type: string
#                        namespace = kubernetes_namespace.dbaas.metadata[0].name
#                           description:namespace = kubernetes_namespace.dbaas.metadata[0].name
#                           type: string
#                       type: object
#                     password:
#                       description: Password is the password for the user.
#                       properties:
#                         key:
#                           description: The key of the secret to select from.  Must be a valid secret key.
#                           type: string
#                         name:
#                           description: 'Name of the referent. More info: https://kubernetes.io/docs/concepts/overview/working-with-objects/names/#names TODO: Add other useful fields. apiVersion, kind, uid?'
#                           type: string
#                         optional:
#                           description: Specify whether the Secret or its key must be defined
#                           type: boolean
#                       required:
#                         - key
#                       type: object
#                     permissions:
#                       description: Permissions is the list of roles that user has in the specified database.
#                       items:
#                         description: MysqlPermission defines a MySQL schema permission
#                         properties:
#                           permissions:
#                             description: Permissions represents the permissions granted on the schema/tables
#                             items:
#                               type: string
#                             type: array
#                           schema:
#                             description: Schema represents the schema to which the permission applies
#                             type: string
#                           tables:
#                             description: Tables represents the tables inside the schema to which the permission applies
#                             items:
#                               type: string
#                             type: array
#                         required:
#                           - permissions
#                           - schema
#                           - tables
#                         type: object
#                       type: array
#                     resourceLimits:
#                       additionalProperties:
#                         anyOf:
#                           - type: integer
#                           - type: string
#                         pattern: ^(\+|-)?(([0-9]+(\.[0-9]*)?)|(\.[0-9]+))(([KMGTPE]i)|[numkMGTPE]|([eE](\+|-)?(([0-9]+(\.[0-9]*)?)|(\.[0-9]+))))?$
#                         x-kubernetes-int-or-string: true
#                       description: 'ResourceLimits allow settings limit per mysql user as defined here: https://dev.mysql.com/doc/refman/5.7/en/user-resources.html'
#                       type: object
#                     user:
#                       description: User is the name of the user that will be created with will access the specified database. This field should be immutable.
#                       type: string
#                   required:
#                     - allowedHosts
#                     - clusterRef
#                     - password
#                     - user
#                   type: object
#                 status:
#                   description: MysqlUserStatus defines the observed state of MysqlUser
#                   properties:
#                     allowedHosts:
#                       description: AllowedHosts contains the list of hosts that the user is allowed to connect from.
#                       items:
#                         type: string
#                       type: array
#                     conditions:
#                       description: Conditions represents the MysqlUser resource conditions list.
#                       items:
#                         description: MySQLUserCondition defines the condition struct for a MysqlUser resource
#                         properties:
#                           lastTransitionTime:
#                             description: Last time the condition transitioned from one status to another.
#                             format: date-time
#                             type: string
#                           lastUpdateTime:
#                             description: The last time this condition was updated.
#                             format: date-time
#                             type: string
#                           message:
#                             description: A human readable message indicating details about the transition.
#                             type: string
#                           reason:
#                             description: The reason for the condition's last transition.
#                             type: string
#                           status:
#                             description: Status of the condition, one of True, False, Unknown.
#                             type: string
#                           type:
#                             description: Type of MysqlUser condition.
#                             type: string
#                         required:
#                           - lastTransitionTime
#                           - message
#                           - reason
#                           - status
#                           - type
#                         type: object
#                       type: array
#                   type: object
#               type: object
#           served: true
#           storage: true
#           subresources:
#             status: {}
#   EOF
# }

#### POSTGRESQL — CloudNativePG Cluster
#
# Migrated from single NFS-backed pod to CNPG on local-path storage.
# CNPG Cluster is managed via kubectl apply (not kubernetes_manifest)
# because the CNPG webhook mutates the spec on apply, causing
# Terraform provider "inconsistent result" errors.
#
# Rollback: apply old deployment yaml, revert service selector to app=postgresql.

# CNPG operand image for the shared pg-cluster. DEFAULT = the image the cluster
# runs today (PostGIS, NO pgvector), so merging this variable is a NO-OP: the
# rendered manifest stays byte-identical until an operator flips it to the
# genuine-pgvector image (ghcr.io/viktorbarzin/cnpg-postgis-pgvector:16-pgvector0.8.0,
# built from claude-memory-mcp deploy/infra/Dockerfile.pgvector) per
# claude-memory-mcp docs/runbooks/hybrid-recall-promotion.md. MUST be a REAL
# pgvector image — NOT pgvecto.rs/VectorChord (vectors.so), which lacks
# CREATE EXTENSION vector / halfvec / hnsw and would leave the availability-gated
# migration silently lexical-only. Changing this rolls a MULTI-TENANT cluster:
# claim presence on db:pg-cluster + take a logical backup first (runbook Phase 2).
variable "pg_cluster_image" {
  type    = string
  default = "ghcr.io/cloudnative-pg/postgis:16"
}

# Ensure the CNPG cluster manifest exists (idempotent kubectl apply)
resource "null_resource" "pg_cluster" {
  triggers = {
    instances      = "1"
    image          = var.pg_cluster_image
    storage_size   = "35Gi"
    storage_class  = "proxmox-lvm-encrypted"
    memory_limit   = "4Gi"
    memory_request = "2816Mi" # req < limit (Burstable); bumping this trigger forces the null_resource re-apply, 2026-07-26
    pg_params      = "v8-shared2048-walcompZSTD-workmem16-max200-ckpt15m-wal4g-minwal1g-archoff-cdelay2500-prewarm-readonly"
    affinity       = "required-hostname-v1"
    hibernation    = "on"
  }

  provisioner "local-exec" {
    command = <<-EOT
      kubectl --kubeconfig ${var.kube_config_path} apply -f - <<'EOF'
      apiVersion: postgresql.cnpg.io/v1
      kind: Cluster
      metadata:
        name: pg-cluster
        namespace: dbaas
        annotations:
          # 2026-10-19: hibernated. CNPG deletes the pod and keeps PVC
          # pg-cluster-1 (and the cluster's config), so the PG16 rollback copy
          # costs no memory or CPU. The nightly PG18 pg_dumpall was
          # restore-tested first (docs/runbooks/pg-cluster-major-upgrade.md).
          # To bring it back, set this and the hibernation trigger above to
          # "off" and apply dbaas: CNPG starts pg-cluster-1 on the same PVC,
          # still read-only (default_transaction_read_only below).
          cnpg.io/hibernation: "on"
      spec:
        # 3 instances (1 primary + 2 replicas) so a single-node drain (e.g.
        # kured's weekly OS-reboot wave) still leaves a primary candidate
        # immediately available for switchover. Previously 2; CNPG would
        # still failover with 2 but only if the lone replica was caught up
        # — during a long WAL backlog the failover would stall the drain.
        # Bumped 2026-05-16 ahead of Monday's first post-fix kured cycle.
        #
        # 2026-10-15: 1 instance. pg-cluster is the PG16 rollback copy after the
        # cutover to pg-cluster-v18 (PG18). Its replicas stream from the host
        # pg-cluster-rw, which CoreDNS now answers with the active cluster's
        # primary, so replicas here would try to follow the PG18 cluster.
        # Rollback: docs/runbooks/pg-cluster-major-upgrade.md.
        instances: 1
        # Hard anti-affinity: force one PG instance per node. Default is
        # `preferred` which let all 3 pods collapse onto k8s-node1 during
        # the 2026-05-26 node4 outage — losing node1 would have killed the
        # whole cluster (no quorum). With 3 instances + 4 worker nodes,
        # `required` is safe under 1-node drain.
        affinity:
          enablePodAntiAffinity: true
          podAntiAffinityType: required
          topologyKey: kubernetes.io/hostname
        imageName: ${var.pg_cluster_image}
        postgresql:
          # pg_prewarm's autoprewarm worker dumps the shared_buffers page list
          # every autoprewarm_interval seconds and reloads it at startup, so a
          # hot index stays hot across a restart instead of being re-read from
          # the HDD one novel query at a time.
          #
          # Added for claude-memory (infra#86): recall embeds each query, and a
          # NOVEL query walks HNSW index pages nothing had cached yet. Measured
          # 2026-09-02 — only 339 of idx_memories_embedding_hnsw's 4,456 pages
          # were resident, and a novel query read 199-491 blocks off sdc at
          # ~8.9 ms each (1.25-2.48 s). After pg_prewarm loaded all 4,456 pages
          # (35 MB, plus 18 MB of table, into a 1 GB shared_buffers) the same
          # queries read 0 blocks and returned in 0.27-0.49 s.
          #
          # Idle time is NOT the variable — a repeated query read 0 blocks at
          # 0 s, 30 s, 60 s and 120 s idle. Nothing evicts these pages once
          # loaded; only a restart loses them, which is exactly what
          # autoprewarm covers. Same pattern immich's own Postgres has run
          # since its clip_index work (stacks/immich/main.tf).
          #
          # shared_preload_libraries is postmaster-level, so this triggers ONE
          # rolling restart (unsupervised/restart, replicas first). Removing an
          # entry later needs a full restart of every instance.
          shared_preload_libraries:
            - pg_prewarm
          parameters:
            search_path: '"$user", public'
            # Both default to these values once the library is loaded; set
            # explicitly so a future default change cannot silently drop the
            # behaviour we depend on.
            pg_prewarm.autoprewarm: "on"
            pg_prewarm.autoprewarm_interval: "300"
            # Cluster grew past the 100-conn default ceiling (~90/100 idle
            # steady-state in May 2026; authentik+matrix alone hold ~55).
            # Bumped to 200 with shared_buffers/effective_cache_size/memory
            # scaled proportionally. work_mem stays at 16MB — that's per
            # sort/hash op, not per connection, so 16MB * 200 isn't the
            # worst case.
            max_connections: "200"
            # 1024MB -> 2048MB, 2026-09-02 (infra#86). The pool was fully
            # subscribed and one tenant owned nearly all of it: dawarich held
            # 127,029 of 131,072 buffers (992 MB) with ZERO free, against
            # claude_memory's 2,290. dawarich's `points` table is 3.5 GB with
            # 4.7 billion buffer hits at a 96.6% hit rate, so that is a real
            # working set, not a runaway query.
            #
            # The effect on a smaller tenant is total: prewarming
            # claude-memory's 4,456-page HNSW index left only 1,095 pages (24%)
            # resident by the time pg_prewarm returned, and 0 within 60 s.
            # Every novel query then re-read its graph path off sdc.
            #
            # NOTE this raises the odds rather than guaranteeing anything —
            # dawarich's working set exceeds 2 GB too, so it can take the extra
            # gigabyte as well. Re-measure residency before assuming it helped.
            shared_buffers: "2048MB"
            # Planner hint for shared_buffers + OS page cache, sized to the new
            # 4Gi container limit.
            effective_cache_size: "3072MB"
            work_mem: "16MB"
            wal_compression: "zstd"
            random_page_cost: "4"
            checkpoint_completion_target: "0.9"
            # Write-reduction (2026-06-29, code-oflt): checkpoints were 100%
            # timer-driven at the 5-min PG default, each firing a full-page-write
            # burst + flush onto the contended sdc HDD. Stretch the timer to 15min
            # and raise max/min_wal_size so size-triggered checkpoints stay rare and
            # WAL segments get recycled (not churned). All three are reloadable
            # (sighup) -> CNPG applies them without a restart. Bounded recovery-time
            # tradeoff; completion_target 0.9 still smears each checkpoint's IO.
            checkpoint_timeout: "15min"
            max_wal_size: "4GB"
            min_wal_size: "1GB"
            # Write-reduction (2026-06-29, analysis #6922). archive_timeout=0 stops
            # the forced 16MB WAL segment switch every 300s that ships NOWHERE:
            # archive_mode is CNPG-managed-on but .spec.backup is empty (no
            # ObjectStore, firstRecoverabilityPoint empty), so it was ~4.6 GB/day of
            # pure-waste WAL on the contended sdc. Daily pg_dump cron remains the real
            # backup (~24h RPO). commit_delay groups concurrent fsyncs to cut fsync
            # IOPS -- SAFE for ALL DBs incl financial: data is still fsynced before
            # COMMIT acks; it only adds <=2.5ms latency under concurrency. (wal_compression
            # also moved pglz->zstd above: ~30-50% smaller full-page images.)
            archive_timeout: "0"
            commit_delay: "2500"
            # 2026-10-15: read-only rollback copy since the PG18 cutover. Its data
            # stays exactly as it was at the cutover. Rollback sets this to "off"
            # (runbook docs/runbooks/pg-cluster-major-upgrade.md).
            default_transaction_read_only: "on"
          enableAlterSystem: true
        enableSuperuserAccess: true
        inheritedMetadata:
          annotations:
            # threshold = free-space % below which autoresizer expands.
            # 10% means "expand when 90% used" (the conventional knob).
            resize.topolvm.io/threshold: "10%"
            resize.topolvm.io/increase: "20%"
            resize.topolvm.io/storage_limit: "100Gi"
        storage:
          # 35Gi = the live PVC size (grown by the autoresizer); never below it.
          size: 35Gi
          storageClass: proxmox-lvm-encrypted
        resources:
          requests:
            cpu: "50m"
            # Request lowered 3Gi->2560Mi 2026-07-26 (Burstable) to free N-1 scheduler
            # headroom on node4 (ClusterCannotTolerateNonGpuNodeLoss). 2560Mi stayed above
            # every member's 14d peak (~2.4Gi).
            #
            # 2026-09-02: shared_buffers went 1->2 GB, which is shared memory and
            # therefore resident, moving expected steady state to ~2.6 GB. The request
            # rises only to 2816Mi rather than back to 3Gi+ — enough to cover the new
            # floor while keeping most of the headroom that 2026-07-26 bought, because
            # node2/node3 sit at 2.2-2.7 GiB of free REQUESTS while their actual usage
            # is ~40%. Limit 3Gi->4Gi leaves room above shared_buffers for backends,
            # sorts and autovacuum.
            memory: "2816Mi"
          limits:
            memory: "4Gi"
      EOF
    EOT
  }
}

#### POSTGRESQL 18 — pg-cluster-v18 (blue-green upgrade from pg-cluster, 2026-10-15)
#
# Viktor asked for pg-cluster to move from Postgres 16 to the newest major while
# the old cluster and its data stay alive until the new one is proven. The new
# cluster runs next to pg-cluster with the same parameters, resources, anti-affinity
# and storage class. Data is copied with pg_dumpall --globals-only plus per-database
# pg_dump | pg_restore --create (ownership and GRANTs preserved, which CNPG's own
# initdb.import does not do: it restores with --no-owner --no-privileges).
#
# Consumers are switched in one place: the postgresql / postgresql-lb Services below
# select the cluster named in var.pg_active_cluster, and CoreDNS (stacks/technitium,
# coredns.tf) answers pg-cluster-rw.dbaas.svc.cluster.local with the active cluster's
# -rw Service. Runbook: docs/runbooks/pg-cluster-major-upgrade.md.
#
# Image: ghcr.io/viktorbarzin/cnpg-postgis-pgvector, built on GitHub Actions from
# claude-memory-mcp deploy/infra/Dockerfile.pgvector (PG 18.6, PostGIS 3.6.4,
# pgvector 0.8.7). Pinned by tag and digest. 2026-10-20: moved from
# 18-pgvector0.8.7 (sha256:30e0bbd9...) to the 2026-10-19 rebuild, which clears
# the two libexpat HIGH findings (Trivy: 0 fixable CRITICAL/HIGH). 2026-11-17:
# moved to 18-pgvector0.8.7-20261117 (rollback: the 20261019 pin above,
# sha256:fb6c811d9f4f5ed3b9998fe24d8b572a191d826c083fb86b93ab9a5a470cd529).
# Its vector.control says `trusted = true`, so a database owner that is not a
# superuser, such as a Cloud Project's p_* role, can CREATE EXTENSION vector
# (Cloud backlog B30, checklist P48). PostGIS stays superuser-only. Same PG
# 18.6, PostGIS 3.6.4 and pgvector 0.8.7 packages; the base picked up Debian
# updates to ca-certificates, libbrotli1, libheif and tzdata.
# tests/cloud-postgres.test.sh checks this pin. Rolled 2026-11-18 03:47-03:54Z
# (writes down ~3.5 min). The CI run that applied it died with Postgres, since
# Woodpecker uses this cluster, so state kept the old trigger; the next commit
# re-applied the identical Cluster spec to record it. Renovate
# leaves ghcr.io/viktorbarzin/** alone (renovate.json5, "Our own images"), so a
# new build lands here by hand. Changing this re-applies null_resource
# pg_cluster_v18: CNPG restarts the replicas, then the primary in place.
variable "pg_cluster_v18_image" {
  type    = string
  default = "ghcr.io/viktorbarzin/cnpg-postgis-pgvector:18-pgvector0.8.7-20261117@sha256:e698b35c929c04922570d5906c6154ce89a267b2507d3ca756e8b59077c361b9"
}

# Which CNPG cluster consumers reach: the postgresql / postgresql-lb Services select
# its primary, and the pg_*_db provisioners create roles and databases on it.
# Rollback to the PG16 cluster = set this back to "pg-cluster" (runbook).
variable "pg_active_cluster" {
  type    = string
  default = "pg-cluster-v18"
}

# 1 while data was copied in, 3 (one primary, two replicas) from the cutover on.
# 2 since 2026-11-03 (was 3). On one physical host and one disk array a third
# copy adds a full set of WAL and checkpoint writes but no protection against a
# host or array failure; the nightly dumps cover that. Two keeps second-scale
# switchovers during node reboots and drains. The third instance had also been
# silently broken since ~2026-11-02 (stuck on an old timeline, see the
# CNPGReplicaWalReceiverDown alert), so the cluster was effectively two already.
variable "pg_cluster_v18_instances" {
  type    = number
  default = 2
}

# Custom exporter queries for the CNPG built-in postgres exporter (port 9187),
# on top of CNPG's own cnpg-default-monitoring set. Prometheus scrapes them through
# the `cnpg` job in stacks/monitoring, which adds the cnpg_cluster label. A metric is
# named cnpg_<query>_<column>.
#
# pg_notification_queue (default app stack ADR-0001, realtime contract, 2026-10-16):
# apps on the default stack relay NOTIFY events over SSE, and the NOTIFY queue
# (8 GB, pg_notify files under PGDATA) is one queue for every database on the
# cluster. A listener that stays inside a long transaction holds the queue tail, the
# queue fills, and once it is full every NOTIFY on the cluster fails at COMMIT.
# Alert PGNotifyQueueHigh (stacks/monitoring) fires above 0.5 for 5m.
#
# cloud_provisioner_foreign_roles (Cloud, 2026-11-13): the number of roles Cloud's
# provisioner administers whose name is not p_*, which pg_hba does not confine
# (cloud_postgres_rules.tf, local.cloud_provisioner_audit_sql). Alert
# CloudProvisionerForeignRole (stacks/monitoring) pages above 0.
#
# cloud_provisioner_role_limits (Cloud, 2026-11-13): over the LOGIN roles Cloud's
# provisioner administers, how many have no CONNECTION LIMIT or one above 8, and
# the sum of their limits (local.cloud_role_limits_audit_sql). Alerts
# CloudProjectRoleUnlimited (above 0) and CloudProjectConnectionsOverCeiling
# (sum above 20) page.
#
# ha_london_recorder (2026-11-28): seconds since ha-london's recorder wrote its
# newest state row, read in database ha_london (ha_london_db.tf). Alert
# HomeAssistantLondonHistoryStale (stacks/monitoring) fires above 1 h.
#
# The cnpg.io/reload label makes the instances reload a changed ConfigMap without a
# restart or a re-apply of the Cluster.
resource "kubernetes_config_map" "pg_custom_queries" {
  metadata {
    name      = "pg-custom-queries"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
    labels = {
      "cnpg.io/reload" = ""
    }
  }
  data = {
    "queries" = <<-EOT
      pg_notification_queue:
        query: "SELECT pg_catalog.pg_notification_queue_usage() AS usage"
        primary: true
        metrics:
          - usage:
              usage: "GAUGE"
              description: "Fraction of the cluster-wide NOTIFY queue in use (0 to 1). NOTIFY fails at COMMIT once it reaches 1."
      cloud_provisioner_foreign_roles:
        query: ${jsonencode(join(" ", [for l in split("\n", trimspace(local.cloud_provisioner_audit_sql)) : trimspace(l)]))}
        primary: true
        metrics:
          - count:
              usage: "GAUGE"
              description: "Roles that Cloud's cloud_provisioner administers and whose name is not p_*; pg_hba does not confine them. Should be 0."
      cloud_provisioner_role_limits:
        query: ${jsonencode(join(" ", [for l in split("\n", trimspace(local.cloud_role_limits_audit_sql)) : trimspace(l)]))}
        primary: true
        metrics:
          - unlimited:
              usage: "GAUGE"
              description: "LOGIN roles that Cloud's cloud_provisioner administers with CONNECTION LIMIT -1 or above 20. Should be 0."
          - connlimit_sum:
              usage: "GAUGE"
              description: "Sum of the CONNECTION LIMITs of the LOGIN roles Cloud's cloud_provisioner administers. Cloud keeps it at or under 80."
      ha_london_recorder:
        query: "SELECT COALESCE(EXTRACT(EPOCH FROM now()) - MAX(last_updated_ts), 0) AS age_seconds FROM states"
        primary: true
        target_databases: ["ha_london"]
        metrics:
          - age_seconds:
              usage: "GAUGE"
              description: "Seconds since ha-london's recorder wrote its newest state row (ha_london_db.tf). Under 300 in normal running."
    EOT
  }
}

# pg_hba rules of pg-cluster-v18, first match wins (CNPG puts them after its
# fixed local, replication and pooler rules and before its default
# `host all all all scram-sha-256`). The first line refuses any connection to
# terraform_state that is not TLS, so Terraform state never crosses the
# network in clear text (ADR-0046, 2026-12-06). It is scoped to that one
# database because most apps still connect with sslmode=disable. scripts/tg
# connects with sslmode=require; pg_dump in the postgresql-backup CronJob uses
# libpq's default, prefer, so it negotiates TLS.
locals {
  pg_cluster_v18_pg_hba = concat(
    ["hostnossl terraform_state all all reject"],
    local.cloud_pg_hba,
  )
}

resource "null_resource" "pg_cluster_v18" {
  depends_on = [kubernetes_config_map.pg_custom_queries]

  triggers = {
    instances      = tostring(var.pg_cluster_v18_instances)
    image          = var.pg_cluster_v18_image
    storage_size   = "40Gi"
    storage_class  = "proxmox-lvm-encrypted-sas"
    memory_limit   = "5Gi"
    memory_request = "3328Mi"
    pg_params      = "v4-max-connections-350"
    affinity       = "required-hostname-v1"
    monitoring     = "custom-queries-v1"
    probes         = "isolation-check-relaxed-v1"
    # pg_hba rules (local.pg_cluster_v18_pg_hba). CNPG reloads on a
    # pg_hba change; it does not restart an instance.
    pg_hba = sha1(jsonencode(local.pg_cluster_v18_pg_hba))
  }

  provisioner "local-exec" {
    command = <<-EOT
      set -e
      # Superuser secret shared with pg-cluster: the new cluster keeps the postgres
      # password every consumer already has (Vault's database engine, the backup
      # CronJobs, pg-cluster-superuser readers). Copied once, without owner
      # references, so it outlives pg-cluster when that is eventually deleted.
      if ! kubectl --kubeconfig ${var.kube_config_path} -n dbaas get secret pg-superuser >/dev/null 2>&1; then
        kubectl --kubeconfig ${var.kube_config_path} -n dbaas get secret pg-cluster-superuser -o json \
          | jq '{apiVersion: "v1", kind: "Secret", type: "kubernetes.io/basic-auth",
                 metadata: {name: "pg-superuser", namespace: "dbaas"},
                 data: {username: .data.username, password: .data.password}}' \
          | kubectl --kubeconfig ${var.kube_config_path} apply -f -
      fi
      kubectl --kubeconfig ${var.kube_config_path} apply -f - <<'EOF'
      apiVersion: postgresql.cnpg.io/v1
      kind: Cluster
      metadata:
        name: pg-cluster-v18
        namespace: dbaas
      spec:
        instances: ${var.pg_cluster_v18_instances}
        affinity:
          enablePodAntiAffinity: true
          podAntiAffinityType: required
          topologyKey: kubernetes.io/hostname
        imageName: ${var.pg_cluster_v18_image}
        primaryUpdateStrategy: unsupervised
        primaryUpdateMethod: restart
        # Liveness and the primary isolation check, loosened 2026-10-19 (Viktor
        # chose this over moving etcd off the shared pve HDD). The primary's
        # liveness probe asks the apiserver for this Cluster; with the 1000 ms
        # default that GET timed out whenever etcd's WAL fsync stalled on sdc,
        # and three failures (30 s) while a replica was also unreachable shut
        # the primary down: the 2026-10-19 05:41 failover, ~3.5 min of outage.
        # requestTimeout 3000 covers the 468 ms mean apiserver latency of the
        # slow windows with room to spare; livenessProbeTimeout 60 gives
        # failureThreshold 6, so self-fencing now takes ~60 s of isolation.
        # timeoutSeconds 10 keeps the kubelet probe longer than the check
        # (3 s apiserver + 1 s per peer). Cost: a genuinely isolated primary
        # keeps accepting writes for up to ~60 s instead of ~30 s.
        livenessProbeTimeout: 60
        probes:
          liveness:
            timeoutSeconds: 10
            isolationCheck:
              enabled: true
              requestTimeout: 3000
              connectionTimeout: 1000
        bootstrap:
          initdb:
            database: app
            owner: app
            encoding: UTF8
            localeCollate: C
            localeCType: C
        superuserSecret:
          name: pg-superuser
        enableSuperuserAccess: true
        certificates:
          # Clients reach this cluster under the old names too (CoreDNS answers
          # pg-cluster-rw with this cluster's -rw Service; postgresql.dbaas selects
          # its primary), so the server certificate carries them.
          serverAltDNSNames:
            - pg-cluster-rw
            - pg-cluster-rw.dbaas
            - pg-cluster-rw.dbaas.svc
            - pg-cluster-rw.dbaas.svc.cluster.local
            - postgresql
            - postgresql.dbaas
            - postgresql.dbaas.svc
            - postgresql.dbaas.svc.cluster.local
        # Parameters, preload libraries and resources match pg-cluster above; the
        # reasoning for each value lives in that resource's comments.
        postgresql:
          # local.pg_cluster_v18_pg_hba: TLS-only terraform_state, then
          # Cloud's rules. JSON is valid YAML here. pg-cluster (the PG16
          # rollback copy) does not carry these rules: a rollback must add
          # them there before Cloud's roles move with it.
          pg_hba: ${jsonencode(local.pg_cluster_v18_pg_hba)}
          shared_preload_libraries:
            - pg_prewarm
          parameters:
            search_path: '"$user", public'
            pg_prewarm.autoprewarm: "on"
            pg_prewarm.autoprewarm_interval: "300"
            # 200 -> 300, 2026-11-16 (Cloud backlog B15, decision V1: Project
            # databases stay on this cluster with raised limits). The 7-day
            # peak of client backends on the primary was 163 (30-day 163, 7-day p95
            # 150), so 200 left Cloud's ceiling of 20 almost no spare. 300 gives
            # Cloud 80 (POSTGRES_CONNECTION_CEILING) with 24 spare:
            # 297 - 163 - 20 (cloud_provisioner, cloud_state) - 10 (role cloud).
            # A postmaster setting: CNPG restarts the replica, then the primary.
            # 300 -> 350, 2026-12-02 (wrongmove bead wm-kbg7, Viktor's call):
            # the 30-day peak of non-Cloud client backends was 194, Cloud
            # reserves 114 (Projects 80, cloud_provisioner and cloud_state 20,
            # role cloud 14; 120 during a console rollout) and role wrongmove
            # is capped at 31, so 347 - 194 - 114 - 31 = 8 spare, 2 during a
            # rollout (docs/agents/databases.md). 300 left -42. Memory: anon
            # 1.06-1.27 GB + shmem 2.25 GB on the primary, 6.6 to 9.6 MiB anon
            # per backend, so 50 more slots need at most 480 MiB of the 5Gi.
            max_connections: "350"
            shared_buffers: "2048MB"
            # 3072MB -> 4096MB with the 5Gi limit, 2026-11-16. A planner hint only.
            effective_cache_size: "4096MB"
            work_mem: "16MB"
            wal_compression: "zstd"
            random_page_cost: "4"
            checkpoint_completion_target: "0.9"
            # 30min since 2026-11-03 (was 15): checkpoint page writes are most of
            # the primary's write IOPS (~33 pages/s); a hot page is now rewritten
            # half as often. Crash recovery replays up to ~30 min of WAL (~30 MB
            # at the measured ~17 KB/s), i.e. seconds.
            checkpoint_timeout: "30min"
            max_wal_size: "4GB"
            min_wal_size: "1GB"
            # 2GB (was the 512MB default): more WAL kept for a replica that falls
            # behind during an outage, so it can catch up instead of needing a
            # re-clone. Costs disk space in pg_wal only.
            wal_keep_size: "2GB"
            archive_timeout: "0"
            commit_delay: "2500"
          enableAlterSystem: true
        inheritedMetadata:
          annotations:
            resize.topolvm.io/threshold: "10%"
            resize.topolvm.io/increase: "20%"
            resize.topolvm.io/storage_limit: "100Gi"
        # CNPG appends its cnpg-default-monitoring ConfigMap to this list
        # (disableDefaultQueries stays false), so the default metrics remain.
        monitoring:
          customQueriesConfigMap:
            - name: pg-custom-queries
              key: queries
        storage:
          size: 40Gi
          # The SAS RAID1 (VG sas) since 2026-11-03: database engines live
          # there. Applies to instances created from now on; existing ones move
          # by being rebuilt one at a time (docs/architecture/storage.md).
          storageClass: proxmox-lvm-encrypted-sas
        resources:
          # 2816Mi/4Gi -> 3328Mi/5Gi, 2026-11-16 (B15), for the 100 extra
          # backends. Measured: (3404 MiB working set - 2048 MB shared_buffers)
          # / 141 backends = 9.6 MiB per backend at most, so 100 more need
          # about 960 MiB above the 7-day peak of 4067 MiB (0 OOM in 30 days).
          # The request rises by 512Mi per instance: k8s-node2 keeps ~3.4 GiB
          # of free requests and the N-1 margin of
          # ClusterCannotTolerateNonGpuNodeLoss drops from 12.7 to 11.7 GiB
          # (measured 2026-11-16).
          requests:
            cpu: "50m"
            memory: "3328Mi"
          limits:
            memory: "5Gi"
      EOF
    EOT
  }
}

# Service that maintains the original postgresql.dbaas endpoint, pointing at the
# primary of var.pg_active_cluster (pg-cluster-v18 since 2026-10-15). CoreDNS
# answers pg-cluster-rw.dbaas.svc.cluster.local with this Service too.
resource "kubernetes_service" "postgresql" {
  metadata {
    name      = "postgresql"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  spec {
    selector = {
      "cnpg.io/cluster"      = var.pg_active_cluster
      "cnpg.io/instanceRole" = "primary"
    }
    port {
      name        = "postgresql"
      port        = 5432
      target_port = 5432
    }
  }
}

# LoadBalancer service for PG primary — accessible from DevVM (10.0.20.200:5432).
# Shares MetalLB IP with other non-conflicting services (Traefik, Dolt, etc.).
resource "kubernetes_service" "postgresql_lb" {
  metadata {
    name      = "postgresql-lb"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
    annotations = {
      "metallb.universe.tf/loadBalancerIPs" = "10.0.20.200"
      "metallb.io/allow-shared-ip"          = "shared"
    }
  }
  lifecycle {
    # MetalLB's controller writes this annotation on the live object;
    # without the ignore every apply strips it and MetalLB re-adds it.
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  spec {
    type = "LoadBalancer"
    selector = {
      "cnpg.io/cluster"      = var.pg_active_cluster
      "cnpg.io/instanceRole" = "primary"
    }
    port {
      name        = "postgresql"
      port        = 5432
      target_port = 5432
    }
  }
}

# Create terraform_state database for remote TF state backend (pg backend).
# User password is managed by Vault Database Secrets Engine (static role rotation).
resource "null_resource" "pg_terraform_state_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "terraform_state"
    username = "terraform_state"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'terraform_state'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE terraform_state WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'terraform_state'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE terraform_state OWNER terraform_state"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE terraform_state TO terraform_state"
        '
    EOT
  }
}

# Create payslip_ingest database for the payslip-ingest webhook service.
# Role password is managed by Vault Database Secrets Engine (static role `pg-payslip-ingest`, 7d rotation).
resource "null_resource" "pg_payslip_ingest_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "payslip_ingest"
    username = "payslip_ingest"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'payslip_ingest'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE payslip_ingest WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'payslip_ingest'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE payslip_ingest OWNER payslip_ingest"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE payslip_ingest TO payslip_ingest"
        '
    EOT
  }
}

# Create paperless_ngx database. Paperless moved off the shared MySQL on
# 2026-09-08: 3.x annotates every documents-list row with an effective_content
# correlated subquery, which costs 6.2s on MySQL against 1.9ms here, because
# Postgres TOASTs the 319MB content column out of line. Underscores, not the
# hyphenated MySQL name, to match every other role on this cluster.
# Role password is managed by Vault Database Secrets Engine (static role `pg-paperless-ngx`, 7d rotation).
#
# This resource and pg_f1_stream_db (now pg_tv_db) kept planning as "to add" after their
# pushes (09-08 and 09-26), which nightly drift detection flagged. CI did
# apply the stack (runs on 09-26 and 09-27 both log "[dbaas] OK"), but this
# stack keeps its state in git (state/stacks/dbaas) and CI's state commit
# never reached master: the push step exited on "nothing staged" after
# scripts/tg had already committed the state itself, so every plan read the
# 09-16 state. Fixed in .woodpecker/default.yml on 2026-09-27. The database
# and role existed all along, and the existence checks below make re-running
# this a no-op beyond recording it in state.
resource "null_resource" "pg_paperless_ngx_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "paperless_ngx"
    username = "paperless_ngx"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'paperless_ngx'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE paperless_ngx WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'paperless_ngx'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE paperless_ngx OWNER paperless_ngx"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE paperless_ngx TO paperless_ngx"
        '
    EOT
  }
}

# Create job_hunter database for the job-hunter scraper service.
# Role password is managed by Vault Database Secrets Engine (static role `pg-job-hunter`, 7d rotation).
resource "null_resource" "pg_job_hunter_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "job_hunter"
    username = "job_hunter"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'job_hunter'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE job_hunter WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'job_hunter'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE job_hunter OWNER job_hunter"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE job_hunter TO job_hunter"
        '
    EOT
  }
}

# Create goodreads_sync database for the Goodreads -> Calibre pipeline.
# Holds one row per shelf item (outcome, reason, md5, calibre id) so each book is
# attempted once and a miss can be explained later.
# Role password is managed by Vault Database Secrets Engine (static role `pg-goodreads-sync`, 7d rotation).
resource "null_resource" "pg_goodreads_sync_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "goodreads_sync"
    username = "goodreads_sync"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'goodreads_sync'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE goodreads_sync WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'goodreads_sync'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE goodreads_sync OWNER goodreads_sync"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE goodreads_sync TO goodreads_sync"
        '
    EOT
  }
}

# Create lesson_harvester database for the lesson-harvester service.
# Role password is managed by Vault Database Secrets Engine (static role `pg-lesson-harvester`, 7d rotation).
resource "null_resource" "pg_lesson_harvester_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "lesson_harvester"
    username = "lesson_harvester"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'lesson_harvester'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE lesson_harvester WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'lesson_harvester'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE lesson_harvester OWNER lesson_harvester"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE lesson_harvester TO lesson_harvester"
        '
    EOT
  }
}

# Create resume database for Reactive Resume (stacks/resume). The role
# already existed with the password kept in Vault secret/resume
# (database_url); the database itself was never created, so v5 and v6
# could not start (found 2026-10-13).
resource "null_resource" "pg_resume_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "resume"
    username = "resume"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'resume'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE resume OWNER resume"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE resume TO resume"
        '
    EOT
  }
}

# Create tripit database for the TripIt travel app (FastAPI + SvelteKit SPA).
# Role password is managed by Vault Database Secrets Engine (static role
# `pg-tripit`, 7d rotation). Tables live in schema `tripit` (alembic creates
# them on the app's first migrate).
resource "null_resource" "pg_tripit_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "tripit"
    username = "tripit"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'tripit'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE tripit WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'tripit'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE tripit OWNER tripit"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE tripit TO tripit"
        '
    EOT
  }
}

# Create nextcloud_todos database + role for the nextcloud-todos service
# (FastAPI; watches the Nextcloud Personal task list). Role password is
# managed by the Vault Database Secrets Engine (static role
# `pg-nextcloud-todos`, 7d rotation). Tables live in schema `nextcloud_todos`
# (alembic creates them on the app's first migrate). Unlike most app DBs we
# also create the schema explicitly + pin the role's search_path to it, so the
# unqualified tables alembic generates land in `nextcloud_todos` rather than
# `public`.
resource "null_resource" "pg_nextcloud_todos_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "nextcloud_todos"
    username = "nextcloud_todos"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'nextcloud_todos'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE nextcloud_todos WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'nextcloud_todos'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE nextcloud_todos OWNER nextcloud_todos"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE nextcloud_todos TO nextcloud_todos"
          psql -U postgres -c "ALTER ROLE nextcloud_todos SET search_path TO nextcloud_todos"
          psql -U postgres -d nextcloud_todos -c "CREATE SCHEMA IF NOT EXISTS nextcloud_todos AUTHORIZATION nextcloud_todos"
        '
    EOT
  }
}

# Create wealthfolio_sync database for the SQLite→PG ETL sidecar that mirrors
# Wealthfolio's daily_account_valuation/accounts/activities into PG so Grafana
# can chart net worth, contributions, and growth.
# Role password is managed by Vault Database Secrets Engine (static role `pg-wealthfolio-sync`, 7d rotation).
resource "null_resource" "pg_wealthfolio_sync_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "wealthfolio_sync"
    username = "wealthfolio_sync"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'wealthfolio_sync'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE wealthfolio_sync WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'wealthfolio_sync'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE wealthfolio_sync OWNER wealthfolio_sync"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE wealthfolio_sync TO wealthfolio_sync"
        '
    EOT
  }
}

# Create instagram_poster database for the IG-curation pipeline. Initial use:
# benchmark_score table written by `instagram_poster.benchmark` CLI (vision-LLM
# scoring per Immich asset). Future: migrate story_queue/decision/ig_posted_media
# off the pod's sqlite PVC into this DB so the pod is fully stateless.
# Role password is managed by Vault Database Secrets Engine
# (static role `pg-instagram-poster`, 7d rotation).
resource "null_resource" "pg_instagram_poster_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "instagram_poster"
    username = "instagram_poster"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'instagram_poster'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE instagram_poster WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'instagram_poster'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE instagram_poster OWNER instagram_poster"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE instagram_poster TO instagram_poster"
        '
    EOT
  }
}

# Create the tv database for the tv site's visitor and viewing record:
# which browser or TV watched which stream, how well it played, and the media
# bytes each client was sent (tv ADR-0014). The app applies its own
# idempotent schema at startup.
# Role password is managed by Vault Database Secrets Engine (static role
# `pg-tv`, rotated Tuesdays 10:00 UTC, away from race weekends).
#
# Database and role were f1_stream until the tv rename (f1-stream plan
# 2026-11-01-tv-rebrand). They were renamed by hand during the cutover
# (ALTER DATABASE f1_stream RENAME TO tv; ALTER ROLE f1_stream RENAME TO tv)
# BEFORE this change was applied, so the existence checks below find both and
# re-running this only records it in state. Applied before that rename, it
# would create an empty tv database and role and the rename would then fail.
resource "null_resource" "pg_tv_db" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    db_name  = "tv"
    username = "tv"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'tv'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE tv WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'tv'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE tv OWNER tv"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE tv TO tv"
        '
    EOT
  }
}

# verify_probe: the login the pg-cluster verify Job uses (stacks/dbaas/verify.sh,
# docs/runbooks/verify-jobs.md; software-currency design, Verification
# contract). It owns only the `verify_probe` scratch database, where the check
# writes, reads back on a replica and drops a table. pg_monitor lets it read
# pg_stat_replication for the lag check; CONNECT on dawarich and claude_memory
# lets it run a PostGIS and a pgvector query where those extensions are used.
# No superuser, no CREATEDB, connection limit 3. The password is set by Vault
# (static role `pg-verify-probe`, stacks/vault) and reaches the Job via ESO.
resource "null_resource" "pg_verify_probe" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    username = "verify_probe"
    grants   = "pg_monitor;connect:dawarich,claude_memory;limit3"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          set -e
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'verify_probe'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE verify_probe WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"' CONNECTION LIMIT 3"
          psql -U postgres -c "ALTER ROLE verify_probe NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION CONNECTION LIMIT 3"
          psql -U postgres -c "GRANT pg_monitor TO verify_probe"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'verify_probe'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE verify_probe OWNER verify_probe"
          psql -U postgres -c "GRANT CONNECT ON DATABASE dawarich, claude_memory TO verify_probe"
        '
    EOT
  }
}

# goldmane_edges_read: a SELECT-only login on the goldmane_edges database,
# which goldmane-edge-aggregator owns (ADR-0014). Infra (stacks/infra-map)
# reads service Flows with it, so its pod never holds the owner's password.
# USAGE on schema public and SELECT on its tables, plus default privileges so
# tables the owner creates later are readable too. No superuser, no CREATEDB,
# connection limit 3. The password is set by Vault (static role
# `pg-goldmane-edges-read`, stacks/vault) and reaches the pod via ESO.
resource "null_resource" "pg_goldmane_edges_read" {
  depends_on = [null_resource.pg_cluster]

  triggers = {
    username = "goldmane_edges_read"
    grants   = "connect,usage,select,default-select:goldmane_edges;limit3"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          set -e
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'goldmane_edges_read'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE goldmane_edges_read WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"' CONNECTION LIMIT 3"
          psql -U postgres -c "ALTER ROLE goldmane_edges_read NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION CONNECTION LIMIT 3"
          psql -U postgres -c "GRANT CONNECT ON DATABASE goldmane_edges TO goldmane_edges_read"
          psql -U postgres -d goldmane_edges -c "GRANT USAGE ON SCHEMA public TO goldmane_edges_read"
          psql -U postgres -d goldmane_edges -c "GRANT SELECT ON ALL TABLES IN SCHEMA public TO goldmane_edges_read"
          psql -U postgres -d goldmane_edges -c "ALTER DEFAULT PRIVILEGES FOR ROLE goldmane_edges IN SCHEMA public GRANT SELECT ON TABLES TO goldmane_edges_read"
        '
    EOT
  }
}

# wealth_grafana: Grafana's read-only login on the wealth database
# (datasource wealth-app-pg, stacks/monitoring wealth_app_datasource.tf). It
# reads schema "grafana" only: views of one household that a wealth migration
# makes (the household is the row in grafana.settings). It has no grant on
# public or pgboss, so it cannot read another household's rows or the tables.
# The schema is made here too, owned by wealth, so the default privileges
# below are in place whichever runs first, this or the migration. Sessions
# default to read-only (default_transaction_read_only; a session can turn it
# off, but it has no grant to write with), with a 30 s statement timeout and
# connection limit 5. It cannot make temporary tables: TEMPORARY on the
# database is revoked from PUBLIC, and the owner wealth keeps its own.
# The password is set by Vault (static role `pg-wealth-grafana`, stacks/vault)
# and reaches Grafana via ESO.
resource "null_resource" "pg_wealth_grafana" {
  depends_on = [null_resource.pg_app_db]

  triggers = {
    username = "wealth_grafana"
    grants   = "connect:wealth;schema-grafana:usage,select,default-select;readonly;timeout30s;limit5;notemp"
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          set -e
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'wealth_grafana'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE wealth_grafana WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"' CONNECTION LIMIT 5"
          psql -U postgres -c "ALTER ROLE wealth_grafana NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOINHERIT CONNECTION LIMIT 5"
          psql -U postgres -c "ALTER ROLE wealth_grafana SET default_transaction_read_only = on"
          psql -U postgres -c "ALTER ROLE wealth_grafana SET statement_timeout = '"'"'30s'"'"'"
          psql -U postgres -c "GRANT CONNECT ON DATABASE wealth TO wealth_grafana"
          psql -U postgres -c "REVOKE TEMPORARY ON DATABASE wealth FROM PUBLIC, wealth_grafana"
          psql -U postgres -d wealth -c "CREATE SCHEMA IF NOT EXISTS grafana AUTHORIZATION wealth"
          psql -U postgres -d wealth -c "GRANT USAGE ON SCHEMA grafana TO wealth_grafana"
          psql -U postgres -d wealth -c "GRANT SELECT ON ALL TABLES IN SCHEMA grafana TO wealth_grafana"
          psql -U postgres -d wealth -c "ALTER DEFAULT PRIVILEGES FOR ROLE wealth IN SCHEMA grafana GRANT SELECT ON TABLES TO wealth_grafana"
        '
    EOT
  }
}

# Old PostgreSQL deployment — kept commented for rollback reference
# resource "kubernetes_deployment" "postgres" {
#   metadata {
#     name      = "postgresql"
#     namespace = kubernetes_namespace.dbaas.metadata[0].name
#     labels    = { tier = var.tier }
#   }
#   spec {
#     replicas = 0  # scaled to 0 during CNPG migration
#     selector { match_labels = { app = "postgresql" } }
#     strategy { type = "Recreate" }
#     template {
#       metadata { labels = { app = "postgresql" } }
#       spec {
#         container {
#           image = "viktorbarzin/postgres:16-master"
#           name  = "postgresql"
#           env { name = "POSTGRES_PASSWORD"; value = var.postgresql_root_password }
#           env { name = "POSTGRES_USER"; value = "root" }
#           port { container_port = 5432; protocol = "TCP"; name = "postgresql" }
#           volume_mount { name = "postgresql-persistent-storage"; mount_path = "/var/lib/postgresql/data" }
#         }
#         volume {
#           name = "postgresql-persistent-storage"
#           nfs { path = "/mnt/main/postgresql/data"; server = var.nfs_server }
#         }
#       }
#     }
#   }
# }

#### PGADMIN

resource "kubernetes_deployment" "pgadmin" {
  metadata {
    name      = "pgadmin"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
    labels = {
      tier = var.tier
      # ADR-0014 service identity: dbaas is a multi-Service namespace, so the
      # namespace alone can't attribute Goldmane flows. Value = the fronting
      # Service name (kubernetes_service.pgadmin is named "pgadmin").
      "service-identity" = "pgadmin"
      # Scale-to-zero enrollment (ADR-0022, batch 4): pure browser admin tool —
      # parked when idle, woken by visiting its ingress.
      "sablier.enable"      = "true"
      "sablier.group"       = "pgadmin"
      "sablier.ready-after" = "5s"
    }
  }
  spec {
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "pgadmin"
      }
    }
    template {
      metadata {
        labels = {
          app = "pgadmin"
          # ADR-0014: Goldmane/Felix stamps POD labels onto flows, so the
          # disambiguating identity must live on the pod template (not just
          # the Deployment metadata above). Not in selector → no replace.
          "service-identity" = "pgadmin"
        }
      }
      spec {
        container {
          image = "dpage/pgadmin4:9.19"
          name  = "pgadmin"
          env {
            name  = "PGADMIN_DEFAULT_EMAIL"
            value = "me@viktorbarzin.me"
          }
          env {
            name = "PGADMIN_DEFAULT_PASSWORD"
            # Changed at startup
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["pgadmin"].manifest.spec.target.name
                key  = "PGADMIN_DEFAULT_PASSWORD"
              }
            }
          }
          port {
            container_port = 80
            name           = "web"
          }
          volume_mount {
            name       = "pgadmin"
            mount_path = "/var/lib/pgadmin/"
          }

          resources {
            requests = {
              cpu    = "25m"
              memory = "450Mi"
            }
            limits = {
              memory = "450Mi"
            }
          }

        }
        volume {
          name = "pgadmin"
          # config_map {
          #   name = "pgadmin-config"
          # }
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.pgadmin_encrypted.metadata[0].name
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
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      spec[0].replicas,                                                                        # SABLIER_MANAGED_REPLICAS — sablier scales replicas (ADR-0022)
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}
resource "kubernetes_service" "pgadmin" {
  metadata {
    name      = "pgadmin"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
  }
  spec {
    selector = {
      "app" = "pgadmin"
    }
    port {
      name = "pgadmin"
      port = 80
    }
  }
}
module "ingress-pgadmin" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # Scale-to-zero (ADR-0022, batch 4): loading-page wake, 3h idle park.
  sablier = {
    group = "pgadmin"
  }
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.dbaas.metadata[0].name
  name            = "pgadmin"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  extra_annotations = {
    "gethomepage.dev/description" = "PostgreSQL admin UI"
  }
}


# The terraform_state dump is piped through age to the offline recovery
# recipient (state/age-recipient.txt; the identity is in Vaultwarden and the
# emergency kit only), so no plaintext copy of the Tier-1 states lands on NFS,
# sda or the Synology (ADR-0046). The states inside are OpenTofu-encrypted
# too; this keeps a dump unreadable even with the transit key. age comes from
# its release tarball, pinned like devvm_age_version in playbooks/devvm.yml:
# the postgres image has no age, and Debian's is too old for age1pq recipients.
locals {
  state_dump_age_version   = "1.4.0"
  state_dump_age_sha256    = "63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd"
  state_dump_age_recipient = trimspace(file("${path.module}/../../../../state/age-recipient.txt"))
}

resource "kubernetes_cron_job_v1" "postgresql-backup" {
  metadata {
    name      = "postgresql-backup"
    namespace = kubernetes_namespace.dbaas.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "daily" means every night.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "daily"
    }
  }
  spec {
    concurrency_policy        = "Replace"
    failed_jobs_history_limit = 5
    schedule                  = "0 0 * * *"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend = true
    # schedule                      = "* * * * *"
    # 600s (was 10s): a 10s deadline silently DROPPED the 2026-06-13 00:00 run
    # when the CronJob controller was late at the midnight backup/IO-storm tick,
    # leaving the last full dump 37h old (fired PostgreSQLBackupStale). 600s lets
    # a brief controller lag still launch the job. Same fix on the other three
    # dbaas backup crons (they share the midnight window).
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 10
    job_template {
      metadata {}
      spec {
        backoff_limit              = 3
        ttl_seconds_after_finished = 10
        template {
          metadata {}
          spec {
            init_container {
              name  = "age"
              image = "docker.io/library/alpine:3.25"
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                wget -qO /tmp/age.tgz "https://github.com/FiloSottile/age/releases/download/v${local.state_dump_age_version}/age-v${local.state_dump_age_version}-linux-amd64.tar.gz"
                echo "${local.state_dump_age_sha256}  /tmp/age.tgz" | sha256sum -c -
                tar -xzf /tmp/age.tgz -C /tmp
                cp /tmp/age/age /tools/age
              EOT
              ]
              volume_mount {
                name       = "tools"
                mount_path = "/tools"
              }
            }
            container {
              name  = "postgresql-backup"
              image = "docker.io/library/postgres:18.7-trixie"
              env {
                name  = "STATE_DUMP_AGE_RECIPIENT"
                value = local.state_dump_age_recipient
              }
              env {
                name = "PGPASSWORD"
                # pg-superuser is the superuserSecret of pg-cluster-v18, which
                # postgresql.dbaas serves. pg-cluster-superuser belongs to the
                # old pg-cluster and stopped matching on 2026-12-06, so the
                # 2026-12-07 night's dump failed on password authentication.
                value_from {
                  secret_key_ref {
                    name = "pg-superuser"
                    key  = "password"
                  }
                }
              }
              command = ["/bin/bash", "-c", <<-EOT
                # No xtrace (-x): it printed the expanded PGPASSWORD into the job
                # log and from there into Loki (found 2026-10-10). pg_dumpall reads
                # PGPASSWORD from the environment set above.
                set -euo pipefail
                # Push to the Pushgateway with Perl's core HTTP::Tiny: the image has no curl
                # or wget, and installing one at run time broke when bullseye-pgdg left apt.
                push_metrics() {
                  perl -MHTTP::Tiny -e 'local $/; my $b = <STDIN>; my $r = HTTP::Tiny->new(timeout => 30)->post($ARGV[0], {content => $b, headers => {"Content-Type" => "text/plain"}}); print STDERR "pushgateway: $r->{status} $r->{reason}\n"; exit($r->{success} ? 0 : 1)' "$1"
                }
                _t0=$(date +%s)
                _rb0=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb0=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)

                export now=$(date +"%Y_%m_%d_%H_%M")
                # One pass over the cluster since 2026-11-03: roles and other globals,
                # then one custom-format dump per database. This job used to run a
                # full pg_dumpall here and a separate postgresql-backup-per-db job
                # dumped every database again at 00:15, so each database was read
                # twice a night on the IOPS-bound sdc. The per-database files keep
                # their old paths (/backup/per-db/<db>/dump_<ts>.dump), so a single-
                # database restore is unchanged; a full restore is globals first,
                # then pg_restore --create of each database (restore-postgresql.md).
                # A manual or pre-upgrade run (scripts/renovate-rails) of this
                # CronJob is therefore still a complete backup of the cluster.
                #
                # Cloud Project databases (p_*, Cloud's ADR-0003) are written to
                # /backup/cloud-per-db/<db>/ instead, apart from the homelab's.
                # Cloud's backup Jobs in namespace cloud mount only that directory,
                # read-only, and /backup/cloud-manual, where Cloud's on-demand
                # dumps go (stacks/cloud). They never mount /backup/per-db.
                # cloud-manual belongs to uid 999, the postgres user of the image
                # Cloud's Jobs run as, because only those Jobs write there.
                pg_dumpall --globals-only -h postgresql.dbaas -U postgres | gzip -9 > /backup/globals_$now.sql.gz
                mkdir -p /backup/per-db /backup/cloud-per-db
                install -d -o 999 -g 999 -m 0750 /backup/cloud-manual
                dbs=$(psql -h postgresql.dbaas -U postgres -t -A -c \
                  "SELECT datname FROM pg_database WHERE datistemplate = false AND datname != 'postgres' ORDER BY datname;")
                total=0; ok=0; failed=0
                for db in $dbs; do
                  total=$((total + 1))
                  case "$db" in
                    p_*) dir="/backup/cloud-per-db/$db" ;;
                    *) dir="/backup/per-db/$db" ;;
                  esac
                  mkdir -p "$dir"
                  # terraform_state goes through age (see the locals above the
                  # CronJob): restore with age -d -i <offline identity>.
                  out="$dir/dump_$now.dump"
                  if [ "$db" = terraform_state ]; then
                    out="$out.age"
                    dump() { pg_dump -Fc -h postgresql.dbaas -U postgres "$db" | /tools/age -r "$STATE_DUMP_AGE_RECIPIENT"; }
                  else
                    dump() { pg_dump -Fc -h postgresql.dbaas -U postgres "$db"; }
                  fi
                  if dump > "$out"; then
                    ok=$((ok + 1)); echo "  $db OK $(( $(stat -c%s "$out") / 1024 )) KiB"
                  else
                    failed=$((failed + 1)); echo "  $db FAILED"; rm -f "$out"
                  fi
                done
                # Rotate — 14 day retention. Top-level dump_*.sql.gz are the old
                # full dumps, which stop being written on 2026-11-03 and age out.
                cd /backup
                find . -maxdepth 1 -name "globals_*.sql.gz" -type f -mtime +14 -delete
                find . -maxdepth 1 -name "dump_*.sql.gz" -type f -mtime +14 -delete
                find . -maxdepth 1 -name "dump_*.sql" -type f -mtime +14 -delete
                find /backup/per-db -name "dump_*.dump*" -type f -mtime +14 -delete
                # Same 14 days for Cloud's nightly and on-demand dumps. A .part
                # file is an on-demand dump whose Job died before it finished.
                find /backup/cloud-per-db -name "dump_*.dump" -type f -mtime +14 -delete
                find /backup/cloud-manual -name "manual_*.dump" -type f -mtime +14 -delete
                find /backup/cloud-manual -name "*.part" -type f -mtime +1 -delete
                _dur=$(($(date +%s) - _t0))
                _rb1=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb1=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                echo "=== Backup Summary ==="
                echo "databases: $total (ok: $ok, failed: $failed)"
                echo "duration: $${_dur}s"
                echo "read:    $(( (_rb1 - _rb0) / 1048576 )) MiB"
                _out_bytes=$(du -cb /backup/globals_$now.sql.gz /backup/per-db/*/dump_$now.dump /backup/per-db/*/dump_$now.dump.age /backup/cloud-per-db/*/dump_$now.dump 2>/dev/null | tail -1 | cut -f1)
                # A failed database fails the job, and the success timestamp below
                # is pushed only when every database dumped.
                if [ "$failed" -gt 0 ] || [ "$total" -eq 0 ]; then
                  echo "per-database dump failures: $failed of $total"; exit 1
                fi
                push_metrics "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/postgresql-backup" <<PGEOF || true
                backup_duration_seconds $${_dur}
                backup_read_bytes $(( _rb1 - _rb0 ))
                backup_written_bytes $(( _wb1 - _wb0 ))
                backup_output_bytes $${_out_bytes}
                backup_databases_total $total
                backup_databases_ok $ok
                backup_databases_failed $failed
                backup_last_success_timestamp $(date +%s)
                PGEOF
              EOT
              ]
              volume_mount {
                name       = "postgresql-backup"
                mount_path = "/backup"
              }
              volume_mount {
                name       = "tools"
                mount_path = "/tools"
                read_only  = true
              }
            }
            volume {
              name = "tools"
              empty_dir {}
            }
            volume {
              name = "postgresql-backup"
              persistent_volume_claim {
                claim_name = module.nfs_postgresql_backup_host.claim_name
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

