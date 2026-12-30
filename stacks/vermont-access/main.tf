############################################################################
# vermont-access: two-year archive of the Vermont complex access-control
# events (infra#176, decided by Viktor 2026-11-11).
#
# The six entrance panels (10.77.1.111-116) and the back-door terminal (.117)
# keep their event log in a ring buffer with no storage: about 9 days on the
# busiest panel (.116). Every day at 00:00 Sofia time this CronJob reads each
# device over ISAPI and appends the new events to the vermont_access database
# on pg-cluster, where events older than two years are deleted.
#
# Script and design notes: files/acs_archive.py (tests: files/test_acs_archive.py).
#
# The NVR (10.77.1.150) keeps its own log in a ring buffer of about two weeks.
# Every day at 00:30 the nvr-log-archive CronJob copies its Operation and
# Exception entries into the same database (table nvr_log), also for two
# years (Emil's request on infra#176, approved by Viktor 2026-12-27). It only
# searches the log. Script: files/nvr_log_archive.py.
#
# Network path: pods SNAT to the node address; OPNsense and rpi-sofia admit the
# k8s nodes to 10.77.1.111-117 on TCP 80 and to 10.77.1.150 on TCP 81 only,
# and the ClusterNetworkPolicies below keep every other namespace, and every
# other address and port, out.
# Runbook: docs/runbooks/cameras-nvr-intercom.md, "Архив на влизанията".
############################################################################

variable "postgresql_host" { type = string }

locals {
  namespace = "vermont-access"
  # 10.77.1.x is 192.168.1.x in the complex (ADR-0035, NETMAP on rpi-sofia).
  complex_alias_cidr = "10.77.1.0/24"
  devices            = [111, 112, 113, 114, 115, 116, 117]
  nvr                = "10.77.1.150"
  nvr_isapi_port     = 81
}

# ADR-0066/0068: the one place this stack picks its restart group.
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "vermont_access" {
  metadata {
    name = local.namespace
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# The panels' admin account (the same one the devvm uses), from emo's Vault tree.
resource "kubernetes_manifest" "panel_credentials" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "vermont-panels"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "vermont-panels"
      }
      data = [{
        secretKey = "PANEL_PASSWORD"
        remoteRef = {
          key      = "emo/vermont-panels"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.vermont_access]
}

# Vault static role pg-vermont-access (stacks/vault app_db_roles.tf) owns the
# password; emo reads it through the projects-emo policy.
resource "kubernetes_manifest" "db_credentials" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "vermont-access-db-creds"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "vermont-access-db-creds"
        template = {
          data = {
            PGHOST     = var.postgresql_host
            PGPORT     = "5432"
            PGDATABASE = "vermont_access"
            PGUSER     = "vermont_access"
            PGPASSWORD = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-vermont-access"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.vermont_access]
}

resource "kubernetes_config_map" "script" {
  metadata {
    name      = "acs-archive-script"
    namespace = kubernetes_namespace.vermont_access.metadata[0].name
  }
  data = {
    "acs_archive.py"     = file("${path.module}/files/acs_archive.py")
    "nvr_log_archive.py" = file("${path.module}/files/nvr_log_archive.py")
  }
}

resource "kubernetes_cron_job_v1" "acs_archive" {
  metadata {
    name      = "acs-archive"
    namespace = kubernetes_namespace.vermont_access.metadata[0].name
  }
  spec {
    # Daily at 00:00 in Sofia. Emil asked for weekly (Monday), but the
    # 2026-12-13 run measured each panel's buffer at about 9,000-9,500 events:
    # .116 holds only about 9.4 days, .115 about 14, .113 about 15, .111 about
    # 18 and .112 about 21. Weekly left .116 two days of slack, so one missed
    # run lost events (VermontAcsArchiveGap). Daily leaves about 8 days to fix
    # a failure, and a run re-reads only OVERLAP_DAYS plus one day.
    schedule                      = "0 0 * * *"
    timezone                      = "Europe/Sofia"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 3600
    job_template {
      metadata {}
      spec {
        # A preempted or evicted pod counts against backoff_limit. On
        # 2026-12-20 k8s-node4 was cordoned and the other nodes were short of
        # memory; the scheduler preempted this pod on k8s-node2 after it had
        # copied .111 and .112, and with backoff_limit 0 the whole run failed
        # (VermontAcsArchiveFailed). Retries are safe: inserts are ON CONFLICT
        # DO NOTHING. 2 retries, not more: a run that gets 401s (wrong
        # password) costs each panel one failed login per attempt, so at most
        # 3 a day, under the panels' login lock. pod_failure_policy with
        # Ignore on DisruptionTarget would be exact, but the provider forces a
        # CronJob replacement for it (see stacks/broker-sync).
        backoff_limit = 2
        # A normal run is about a minute (about 800 requests in sequence,
        # tested from the devvm 2026-11-11).
        active_deadline_seconds    = 1800
        ttl_seconds_after_finished = 604800
        template {
          metadata {
            labels = {
              app = "acs-archive"
            }
            annotations = {
              "checksum/script" = sha1(file("${path.module}/files/acs_archive.py"))
            }
          }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            container {
              name = "archive"
              # python3, requests and psql come baked into job-runtime.
              image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
              command = ["python3", "/app/acs_archive.py", "run"]
              env_from {
                secret_ref {
                  name = "vermont-access-db-creds"
                }
              }
              env_from {
                secret_ref {
                  name = "vermont-panels"
                }
              }
              env {
                name  = "DEVICES"
                value = join(",", local.devices)
              }
              env {
                name  = "RETENTION"
                value = "2 years"
              }
              env {
                name  = "PUSHGATEWAY_URL"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/vermont-acs-archive"
              }
              volume_mount {
                name       = "script"
                mount_path = "/app"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "128Mi"
                }
                limits = {
                  memory = "256Mi"
                }
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.script.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  depends_on = [kubernetes_manifest.panel_credentials, kubernetes_manifest.db_credentials]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# The NVR's own log, next to the access events (see the header). Same image,
# secrets and database as acs-archive; a separate Job so an NVR outage does not
# fail the panel archive, and its own alerts (VermontNvrLogArchive*).
resource "kubernetes_cron_job_v1" "nvr_log_archive" {
  metadata {
    name      = "nvr-log-archive"
    namespace = kubernetes_namespace.vermont_access.metadata[0].name
  }
  spec {
    # 00:30, not 00:00: the NVR restarts itself every Sunday at 00:00 and
    # answers again at about 00:02 (its log, 08.11 and 15.11.2026). The NVR
    # keeps about two weeks, so daily runs leave about 13 days to fix a failure.
    schedule                      = "30 0 * * *"
    timezone                      = "Europe/Sofia"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 3600
    job_template {
      metadata {}
      spec {
        # As acs-archive: retries are safe (ON CONFLICT DO NOTHING), and a
        # wrong password costs at most 3 failed logins a day, because a run
        # stops at the first refused search.
        backoff_limit = 2
        # A normal run is about 12 searches (2 days x 2 types x 2-4 pages).
        active_deadline_seconds    = 1800
        ttl_seconds_after_finished = 604800
        template {
          metadata {
            labels = {
              app = "nvr-log-archive"
            }
            annotations = {
              "checksum/script" = sha1(join("", [
                file("${path.module}/files/nvr_log_archive.py"),
                file("${path.module}/files/acs_archive.py"),
              ]))
            }
          }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            container {
              name    = "archive"
              image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
              command = ["python3", "/app/nvr_log_archive.py", "run"]
              env_from {
                secret_ref {
                  name = "vermont-access-db-creds"
                }
              }
              # The NVR's admin account has the panels' password
              # (secret/emo/vermont-panels); its Viewer account owners cannot
              # read the log.
              env {
                name = "NVR_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "vermont-panels"
                    key  = "PANEL_PASSWORD"
                  }
                }
              }
              env {
                name  = "NVR_URL"
                value = "http://${local.nvr}:${local.nvr_isapi_port}"
              }
              env {
                name  = "RETENTION"
                value = "2 years"
              }
              env {
                name  = "PUSHGATEWAY_URL"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/vermont-nvr-log-archive"
              }
              volume_mount {
                name       = "script"
                mount_path = "/app"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "128Mi"
                }
                limits = {
                  memory = "256Mi"
                }
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.script.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  depends_on = [kubernetes_manifest.panel_credentials, kubernetes_manifest.db_credentials]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# Every pod SNATs to its node's address, and OPNsense and rpi-sofia can only
# see node addresses, so the pod-level boundary is here. Tier Admin is
# evaluated before namespace NetworkPolicies; v1alpha2 because Calico 3.33
# does not enforce v1alpha1 AdminNetworkPolicy (infra#123). Same shape as the
# retired stacks/ivms complex-alias-ivms-only policy.
resource "kubernetes_manifest" "complex_alias_others_denied" {
  manifest = {
    apiVersion = "policy.networking.k8s.io/v1alpha2"
    kind       = "ClusterNetworkPolicy"
    metadata = {
      name = "complex-alias-vermont-access-only"
    }
    spec = {
      tier     = "Admin"
      priority = 20
      subject = {
        namespaces = {
          matchExpressions = [{
            key      = "kubernetes.io/metadata.name"
            operator = "NotIn"
            values   = [kubernetes_namespace.vermont_access.metadata[0].name]
          }]
        }
      }
      egress = [{
        name   = "deny-complex-alias"
        action = "Deny"
        to     = [{ networks = [local.complex_alias_cidr] }]
      }]
    }
  }
}

# vermont-access itself: the seven devices on TCP 80 and the NVR's ISAPI on
# TCP 81, nothing else in the complex (the cameras and the NVR's other ports
# stay out).
resource "kubernetes_manifest" "complex_alias_devices_only" {
  manifest = {
    apiVersion = "policy.networking.k8s.io/v1alpha2"
    kind       = "ClusterNetworkPolicy"
    metadata = {
      name = "vermont-access-devices-only"
    }
    spec = {
      tier     = "Admin"
      priority = 21
      subject = {
        namespaces = {
          matchLabels = {
            "kubernetes.io/metadata.name" = kubernetes_namespace.vermont_access.metadata[0].name
          }
        }
      }
      egress = [
        {
          name      = "accept-acs-devices-http"
          action    = "Accept"
          to        = [{ networks = [for d in local.devices : "10.77.1.${d}/32"] }]
          protocols = [{ tcp = { destinationPort = { number = 80 } } }]
        },
        {
          name      = "accept-nvr-isapi"
          action    = "Accept"
          to        = [{ networks = ["${local.nvr}/32"] }]
          protocols = [{ tcp = { destinationPort = { number = local.nvr_isapi_port } } }]
        },
        {
          name   = "deny-rest-of-complex"
          action = "Deny"
          to     = [{ networks = [local.complex_alias_cidr] }]
        },
      ]
    }
  }
}
