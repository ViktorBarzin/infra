# netsec: the shipper for what the network IDS records
# (docs/plans/2026-11-10-network-ids.md, docs/architecture/network-security-monitoring.md).
#
#   OPNsense syslog-ng --TCP 10.0.20.211:5140--> Vector --HTTP--> ClickHouse netsec.*
#   goflow2 sidecar ----vector 6000 (in-cluster)-^                 (stacks/claude-sessions)
#
# Its own Vector, same image and config pattern as rybbit's event-pipeline
# (stacks/rybbit/event_pipeline.tf), kept separate so a netsec fault cannot
# stop app analytics. Config and unit tests: files/vector.yaml.

locals {
  namespace = "netsec"
  # Free address in the MetalLB pool 10.0.20.200-220
  # (docs/architecture/networking.md, LoadBalancer table).
  lb_ip = "10.0.20.211"
  # OPNsense's own addresses on VLAN 20 and VLAN 10. ETP Local keeps them as
  # the source, so the LB source ranges and the NetworkPolicy both see them.
  opnsense_sources = ["10.0.20.1/32", "10.0.10.1/32"]
  # The London Flint's tunnel address. The tunnel has no masquerade, so its
  # posts (london-netify, port 5141) arrive from this address.
  london_sources = ["10.3.2.6/32"]
}

locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "netsec" {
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

# netsec_writer's password, from the same Vault path the ClickHouse server
# reads it from (secret/claude-sessions).
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "netsec-secrets"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "netsec-secrets"
      }
      data = [
        {
          secretKey = "netsec_writer_password"
          remoteRef = {
            key      = "claude-sessions"
            property = "netsec_writer_password"
          }
        },
        {
          # read-only on netsec.eve, for the netsec-alerts CronJob below
          secretKey = "netsec_alerts_password"
          remoteRef = {
            key      = "claude-sessions"
            property = "netsec_alerts_password"
          }
        },
      ]
    }
  }
  depends_on = [kubernetes_namespace.netsec]
}

resource "kubernetes_config_map" "vector" {
  metadata {
    name      = "netsec-vector"
    namespace = kubernetes_namespace.netsec.metadata[0].name
  }
  data = {
    "vector.yaml" = file("${path.module}/files/vector.yaml")
  }
}

resource "kubernetes_deployment" "vector" {
  metadata {
    name      = "netsec-vector"
    namespace = kubernetes_namespace.netsec.metadata[0].name
    labels = {
      app  = "netsec-vector"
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
        app = "netsec-vector"
      }
    }
    template {
      metadata {
        labels = {
          app = "netsec-vector"
        }
        annotations = {
          "prometheus.io/scrape"           = "true"
          "prometheus.io/port"             = "9598"
          "prometheus.io/path"             = "/metrics"
          "dependency.kyverno.io/wait-for" = "clickhouse.claude-sessions:8123"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "vector"
          image = "docker.io/timberio/vector:0.63.0-debian"
          args  = ["--config", "/etc/vector/vector.yaml"]
          port {
            name           = "opnsense"
            container_port = 5140
          }
          port {
            name           = "london"
            container_port = 5141
          }
          port {
            name           = "shippers"
            container_port = 6000
          }
          port {
            name           = "otlp-http"
            container_port = 4318
          }
          port {
            name           = "metrics"
            container_port = 9598
          }
          readiness_probe {
            tcp_socket {
              port = 6000
            }
            period_seconds = 10
          }
          liveness_probe {
            tcp_socket {
              port = 6000
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            failure_threshold     = 5
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/vector/vector.yaml"
            sub_path   = "vector.yaml"
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/lib/vector"
          }
          volume_mount {
            name       = "secrets"
            mount_path = "/etc/vector/secrets"
            read_only  = true
          }
          # Steady state is 130-200 MiB. When ClickHouse refuses writes (an
          # outage, or netsec_writer's hourly quota) every sink fills its
          # memory buffer (210,000 events in all; eve rows are ~3 KB in
          # memory) and holds 2 requests in retry (files/vector.yaml). Measured
          # 2026-12-16 during a DNS flood: buffers ~150 MB, the pod at 512Mi
          # with adaptive concurrency, killed. 1Gi leaves room for the cap.
          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              memory = "1Gi"
            }
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.vector.metadata[0].name
          }
        }
        volume {
          name = "secrets"
          secret {
            secret_name = "netsec-secrets"
          }
        }
        # Vector's data_dir (checkpoints only); sink buffers are in memory.
        volume {
          name = "data"
          empty_dir {
            size_limit = "256Mi"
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
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_manifest.external_secret]
}

# In-cluster shippers (the goflow2 sidecar) send here, and Alloy sends the
# node-local-dns query lines over OTLP/HTTP (port 4318, phase 4).
resource "kubernetes_service" "vector" {
  metadata {
    name      = "netsec-vector"
    namespace = kubernetes_namespace.netsec.metadata[0].name
    labels = {
      app = "netsec-vector"
    }
  }
  spec {
    selector = {
      app = "netsec-vector"
    }
    port {
      name        = "shippers"
      port        = 6000
      target_port = 6000
    }
    port {
      name        = "otlp-http"
      port        = 4318
      target_port = 4318
    }
  }
}

# OPNsense sends raw EVE JSON lines here (phase 2), and the London Flint posts
# its DPI and DNS lines to 5141. Dedicated IP with externalTrafficPolicy Local
# so the source stays the sender's own address; the NetworkPolicy below keeps
# each sender to its own port.
resource "kubernetes_service" "opnsense" {
  metadata {
    name      = "netsec-opnsense"
    namespace = kubernetes_namespace.netsec.metadata[0].name
    labels = {
      app = "netsec-vector"
    }
    annotations = {
      "metallb.io/loadBalancerIPs" = local.lb_ip
    }
  }
  spec {
    type                        = "LoadBalancer"
    external_traffic_policy     = "Local"
    load_balancer_source_ranges = concat(local.opnsense_sources, local.london_sources)
    selector = {
      app = "netsec-vector"
    }
    port {
      name        = "eve"
      port        = 5140
      target_port = 5140
      protocol    = "TCP"
    }
    port {
      name        = "london"
      port        = 5141
      target_port = 5141
      protocol    = "TCP"
    }
  }
  lifecycle {
    # METALLB_LIFECYCLE_V1
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
}

# Only OPNsense, the London Flint, the goflow2 sidecar, Alloy and Prometheus
# reach the pod.
resource "kubernetes_network_policy" "vector" {
  metadata {
    name      = "netsec-vector"
    namespace = kubernetes_namespace.netsec.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = {
        app = "netsec-vector"
      }
    }
    policy_types = ["Ingress"]
    ingress {
      dynamic "from" {
        for_each = local.opnsense_sources
        content {
          ip_block {
            cidr = from.value
          }
        }
      }
      ports {
        port     = "5140"
        protocol = "TCP"
      }
    }
    ingress {
      dynamic "from" {
        for_each = local.london_sources
        content {
          ip_block {
            cidr = from.value
          }
        }
      }
      ports {
        port     = "5141"
        protocol = "TCP"
      }
    }
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "monitoring"
          }
        }
        pod_selector {
          match_labels = {
            app = "goflow2"
          }
        }
      }
      ports {
        port     = "6000"
        protocol = "TCP"
      }
    }
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "monitoring"
          }
        }
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name" = "alloy"
          }
        }
      }
      ports {
        port     = "4318"
        protocol = "TCP"
      }
    }
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "monitoring"
          }
        }
      }
      ports {
        port     = "9598"
        protocol = "TCP"
      }
    }
  }
}

# netsec-alerts (network IDS plan, decision 9): every 15 minutes, Suricata malware
# and C2 alerts that involve one of our hosts go to Alertmanager with
# lane=security, so Slack #alerts. CrowdSec whitelists private sources, so an
# infected home host never becomes a CrowdSec alert; this is the path that
# reports it. Query and its test: files/alerts.sql, files/alerts_test.sh.
# Since 2026-12-27 it is the `alerts` container of the netsec-agh Deployment
# below, a loop, instead of a CronJob (Viktor, R730 disk-operations plan: 96
# pods a day). Each successful run pushes netsec_alerts_last_success_timestamp
# for NetsecAlertsStale.
resource "kubernetes_config_map" "alerts" {
  metadata {
    name      = "netsec-alerts"
    namespace = kubernetes_namespace.netsec.metadata[0].name
  }
  data = {
    "alerts.sql" = file("${path.module}/files/alerts.sql")
    "alerts.sh"  = file("${path.module}/files/alerts.sh")
  }
}

# netsec-technitium: every 6 hours (every 15 minutes until 2026-12-27; Viktor,
# R730 disk-operations plan), copies new rows of Technitium's Postgres query
# log (technitium.dns_logs) into netsec.technitium, so the home LAN and
# VLAN 20, whose lookups never cross OPNsense, are in ClickHouse too. The
# query runs on the ClickHouse server through postgresql(); this pod only
# sends it. Script and query: files/technitium_pull.{sh,sql}.
resource "kubernetes_manifest" "technitium_pg" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "netsec-technitium-pg"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "netsec-technitium-pg"
      }
      data = [{
        # Vault static role pg-technitium, the same one Grafana and
        # dns-digest read; each run reads the current password.
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-technitium"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.netsec]
}

resource "kubernetes_config_map" "technitium_pull" {
  metadata {
    name      = "netsec-technitium"
    namespace = kubernetes_namespace.netsec.metadata[0].name
  }
  data = {
    "technitium_pull.sh"  = file("${path.module}/files/technitium_pull.sh")
    "technitium_pull.sql" = file("${path.module}/files/technitium_pull.sql")
  }
}

resource "kubernetes_cron_job_v1" "technitium_pull" {
  metadata {
    name      = "netsec-technitium"
    namespace = kubernetes_namespace.netsec.metadata[0].name
  }
  spec {
    schedule                      = "13 */6 * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        # Two retries, were 0 until 2026-12-10. With no
        # retry, one transient miss failed the whole run and raised
        # CronJobFailingRepeatedly: cluster DNS not resolving the ClickHouse
        # Service (2026-12-08 13:00 and 14:00) and ClickHouse restarting on
        # another node during a kured drain (2026-12-10 04:00). A retry is
        # safe because the pull is idempotent (technitium_pull.sql keeps each
        # dlid to one copy). 1800 s (600 until 2026-12-27) fits a run that
        # copies a busy 6 hours in up to 16 rounds (files/technitium_pull.sh),
        # the pod backoff between tries, and the 240 s ClickHouse wait.
        backoff_limit           = 2
        active_deadline_seconds = 1800
        template {
          metadata {
            labels = {
              app = "netsec-technitium"
            }
          }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            container {
              name    = "pull"
              image   = "clickhouse/clickhouse-server:26.11.22.26"
              command = ["/bin/bash", "/scripts/technitium_pull.sh"]
              env {
                name  = "CH_HOST"
                value = "clickhouse.claude-sessions.svc.cluster.local"
              }
              env {
                name  = "PUSHGATEWAY"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                name = "NETSEC_WRITER_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "netsec-secrets"
                    key  = "netsec_writer_password"
                  }
                }
              }
              env {
                name = "PG_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "netsec-technitium-pg"
                    key  = "password"
                  }
                }
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "64Mi"
                }
                # clickhouse-client is the clickhouse-server image's single binary,
                # several hundred MB. Its pages count against this limit, so at 256Mi
                # each run sat at 99.7% of the limit and re-read the binary from the
                # node disk: 83% of the run stalled on IO, 3,700 refaults/s
                # (measured 2026-12-27 while calibrating ContainerMemoryThrashing).
                # The request stays at 64Mi: a run lasts minutes every 6 hours.
                limits = {
                  memory = "1Gi"
                }
              }
            }
            volume {
              name = "scripts"
              config_map {
                name = kubernetes_config_map.technitium_pull.metadata[0].name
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
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
  depends_on = [kubernetes_manifest.technitium_pg]
}

# netsec-agh: every 5 minutes (every minute until 2026-12-29; Viktor, R730
# disk cuts: one insert makes a part in technitium and in technitium_hourly),
# copies new entries of the Sofia Flint's AdGuard Home query log into
# netsec.technitium (instance 'agh'), so its rows land up to 5 minutes late.
# Since 2026-12-26 AGH
# on the Flint answers the household, and Technitium sees only the names AGH
# forwards to it (.lan, .me, reverse). AGH keeps its log in memory only, so
# this reads it over SSH with a key the router pins to one command,
# files/sofia_agh_querylog.sh. Collector and tests: files/agh_pull{,_test}.py.
resource "kubernetes_manifest" "agh_ssh" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "netsec-agh-ssh"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "netsec-agh-ssh"
      }
      data = [{
        # The router's authorized_keys line for this key runs only
        # files/sofia_agh_querylog.sh (comment netsec-agh@k8s).
        secretKey = "id_ed25519"
        remoteRef = {
          key      = "netsec"
          property = "agh_flint_ssh_key"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.netsec]
}

resource "kubernetes_config_map" "agh_pull" {
  metadata {
    name      = "netsec-agh"
    namespace = kubernetes_namespace.netsec.metadata[0].name
  }
  data = {
    "agh_pull.py" = file("${path.module}/files/agh_pull.py")
    # The Sofia Flint's host key, from the repo's pinned router host keys.
    "known_hosts" = join("\n", [for l in split("\n", file("${path.module}/../../scripts/ci/router-known-hosts")) : l if startswith(l, "192.168.1.1 ")])
  }
}

resource "kubernetes_deployment" "agh_pull" {
  metadata {
    name      = "netsec-agh"
    namespace = kubernetes_namespace.netsec.metadata[0].name
    labels = {
      app  = "netsec-agh"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    # One writer at a time: the collector dedupes against what is stored, but
    # two pods inserting the same minute at once could both miss each other.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "netsec-agh"
      }
    }
    template {
      metadata {
        labels = {
          app = "netsec-agh"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name    = "pull"
          image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
          command = ["python3", "-u", "/app/agh_pull.py"]
          env {
            name  = "CH_URL"
            value = "http://clickhouse.claude-sessions.svc.cluster.local:8123"
          }
          env {
            name  = "PUSHGATEWAY"
            value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
          }
          env {
            name  = "ROUTER"
            value = "root@192.168.1.1"
          }
          env {
            name  = "SSH_KEY"
            value = "/ssh/id_ed25519"
          }
          env {
            name  = "KNOWN_HOSTS"
            value = "/app/known_hosts"
          }
          env {
            name = "NETSEC_WRITER_PASSWORD"
            value_from {
              secret_key_ref {
                name = "netsec-secrets"
                key  = "netsec_writer_password"
              }
            }
          }
          volume_mount {
            name       = "app"
            mount_path = "/app"
            read_only  = true
          }
          volume_mount {
            name       = "ssh"
            mount_path = "/ssh"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "48Mi"
            }
            limits = {
              memory = "192Mi"
            }
          }
        }
        # netsec-alerts (see the ConfigMap above), every 15 minutes start to
        # start. alerts.sql looks back 25 minutes, so a run that spends its
        # 230 s of ClickHouse retries still loses no hit, though rows reach
        # ClickHouse up to 5 minutes after the event (Vector batches). A
        # failed run is logged and the loop goes on; NetsecAlertsStale fires
        # when no run has succeeded for 45 minutes.
        container {
          name  = "alerts"
          image = "curlimages/curl:8.24.0"
          command = ["/bin/sh", "-c", <<-EOT
            while true; do
              start=$(date +%s)
              if sh /etc/netsec-alerts/alerts.sh; then
                printf 'netsec_alerts_last_success_timestamp %s\n' "$(date +%s)" |
                  curl -fsS --max-time 15 --data-binary @- \
                    http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/netsec-alerts ||
                  echo "netsec-alerts: heartbeat push failed"
              else
                echo "netsec-alerts: run failed"
              fi
              left=$((900 - ($(date +%s) - start)))
              [ "$left" -gt 0 ] && sleep "$left"
            done
          EOT
          ]
          env {
            name = "NETSEC_ALERTS_PASSWORD"
            value_from {
              secret_key_ref {
                name = "netsec-secrets"
                key  = "netsec_alerts_password"
              }
            }
          }
          volume_mount {
            name       = "alerts"
            mount_path = "/etc/netsec-alerts"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "5m"
              memory = "16Mi"
            }
            limits = {
              memory = "32Mi"
            }
          }
        }
        volume {
          name = "app"
          config_map {
            name = kubernetes_config_map.agh_pull.metadata[0].name
          }
        }
        volume {
          name = "ssh"
          secret {
            secret_name  = "netsec-agh-ssh"
            default_mode = "0400"
          }
        }
        volume {
          name = "alerts"
          config_map {
            name = kubernetes_config_map.alerts.metadata[0].name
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
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_manifest.agh_ssh, kubernetes_manifest.external_secret]
}
