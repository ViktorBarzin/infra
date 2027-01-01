# Server journals agent (network IDS plan phase 4; docs/runbooks/network-ids.md).
#
# One CrowdSec agent, a Deployment with a single replica, reads the sshd
# journals that the servers already ship to Loki: Proxmox, the devvm, rpi-sofia
# and the k8s nodes. Nothing is installed on any server. It runs apart from the
# pod-log agent (agent.tf) because a Loki outage crashes it ("loki is not
# ready"), and HTTP and mail detection must not stop with Loki.
#
# The journal lines in Loki are bare messages, so each query rebuilds a syslog
# line ("<time> <host> sshd[1]: <message>") with line_format; the stock
# syslog-logs and sshd-logs parsers then work unchanged.
#
# Enforcing since 2026-11-11 (Viktor reviewed the simulated decisions early),
# like the OPNsense agent. The machine "journals" is registered by the crowdsec-reconciler
# Deployment with the password from Vault secret/platform
# crowdsec_journals_agent_password.

locals {
  journals_line_format = "| line_format `{{ __timestamp__ | date \"Jan _2 15:04:05\" }} %s sshd[1]: {{ __line__ }}`"
  journals_sources = [
    { query = "{job=\"sshd-pve\"}", host = "pve" },
    { query = "{job=\"sshd-devvm\"}", host = "devvm" },
  ]
  # No rpi-sofia or k8s-node source (removed 2026-12-05): neither ships sshd
  # lines to Loki, so their queries matched 0 lines, and the agent re-polled
  # each empty stream about 25 times a second (Loki 2.8 -> 51 queries/s, about
  # 1 core with Loki's own per-query log lines). Add a source back only after
  # its sshd lines are in Loki.
  journals_acquisition = join("---\n", [for s in local.journals_sources : yamlencode({
    source         = "loki"
    url            = "http://loki.monitoring.svc.cluster.local:3100"
    mode           = "tail"
    query          = "${s.query} ${format(local.journals_line_format, s.host)}"
    wait_for_ready = "60s"
    labels         = { type = "syslog" }
  })])
}

resource "kubernetes_config_map" "crowdsec_journals" {
  metadata {
    name      = "crowdsec-journals"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
  data = {
    "loki.yaml"       = local.journals_acquisition
    "simulation.yaml" = "simulation: false\nexclusions: []\n"
  }
}

resource "kubernetes_manifest" "crowdsec_journals_agent_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "crowdsec-journals-agent"
      namespace = kubernetes_namespace.crowdsec.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "crowdsec-journals-agent"
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "platform"
          property = "crowdsec_journals_agent_password"
        }
      }]
    }
  }
}

resource "kubernetes_deployment" "crowdsec_journals" {
  metadata {
    name      = "crowdsec-journals"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      "app.kubernetes.io/name" = "crowdsec-journals"
      tier                     = var.tier
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        "app.kubernetes.io/name" = "crowdsec-journals"
      }
    }
    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "crowdsec-journals"
          # Scraped by the crowdsec-agent job (regex crowdsec;agent-journals).
          "k8s-app" = "crowdsec"
          type      = "agent-journals"
          tier      = var.tier
        }
        annotations = {
          "checksum/config"    = sha256(local.journals_acquisition)
          "checksum/whitelist" = local.crowdsec_whitelists_checksum
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          name  = "crowdsec-agent"
          image = "crowdsecurity/crowdsec:v1.8.3"
          env {
            name  = "DISABLE_LOCAL_API"
            value = "true"
          }
          env {
            name  = "DISABLE_ONLINE_API"
            value = "true"
          }
          # The image refuses to start without a volume on /var/lib/crowdsec/data
          # unless this is set (the chart sets it for its agents too). The agent
          # keeps no database; the emptyDir holds the hub's data files.
          env {
            name  = "CROWDSEC_BYPASS_DB_VOLUME_CHECK"
            value = "true"
          }
          env {
            name  = "LOCAL_API_URL"
            value = "http://crowdsec-service.crowdsec.svc.cluster.local:8080"
          }
          env {
            name  = "AGENT_USERNAME"
            value = "journals"
          }
          env {
            name = "AGENT_PASSWORD"
            value_from {
              secret_key_ref {
                name = "crowdsec-journals-agent"
                key  = "password"
              }
            }
          }
          env {
            name  = "COLLECTIONS"
            value = "crowdsecurity/linux crowdsecurity/sshd"
          }
          port {
            name           = "metrics"
            container_port = 6060
            protocol       = "TCP"
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/crowdsec/acquis.d/loki.yaml"
            sub_path   = "loki.yaml"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/crowdsec/simulation.yaml"
            sub_path   = "simulation.yaml"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/lib/crowdsec/data"
          }
          volume_mount {
            name       = "whitelist"
            mount_path = "/etc/crowdsec/parsers/s02-enrich/whitelist.yaml"
            sub_path   = "whitelist.yaml"
            read_only  = true
          }
          # The home address is never banned (main.tf, crowdsec_home_never_ban_*).
          volume_mount {
            name       = "whitelist"
            mount_path = "/etc/crowdsec/postoverflows/s00-enrich/home-never-ban-s00.yaml"
            sub_path   = "home-never-ban-s00.yaml"
            read_only  = true
          }
          volume_mount {
            name       = "whitelist"
            mount_path = "/etc/crowdsec/postoverflows/s01-whitelist/home-never-ban.yaml"
            sub_path   = "home-never-ban.yaml"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "25m"
              memory = "96Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.crowdsec_journals.metadata[0].name
          }
        }
        volume {
          name = "data"
          empty_dir {
            size_limit = "256Mi"
          }
        }
        volume {
          name = "whitelist"
          config_map {
            name = "crowdsec-whitelist"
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
  depends_on = [kubernetes_manifest.crowdsec_journals_agent_secret]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
    ]
  }
}
