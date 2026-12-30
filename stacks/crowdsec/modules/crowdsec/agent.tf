# The cluster log agent: ONE CrowdSec agent (a Deployment with one replica)
# reads the Traefik access logs and the mailserver logs through the
# Kubernetes API (`source: kubernetes`) and runs the HTTP and mail scenarios.
#
# Until 2026-12-28 this was the chart's agent DaemonSet, one pod per node,
# each tailing /var/log/containers on its own node. Five of the six pods held
# little: the work went to whichever node ran a Traefik pod, and each Traefik
# replica's requests filled separate buckets. One agent sees every replica, so
# its buckets count a client's requests across all of Traefik. It saves about
# 500 MiB of memory requests.
#
# No Loki in the path: Loki's outages would stop detection, and the Loki
# datasource starts at "now" after each restart (the journals agent in
# journals.tf crash-loops whenever Loki is not ready). The kubernetes
# datasource streams each container's log from the kubelet, starts at the
# current end of the log, and follows pods as they come and go.
#
# Mail lines carry type `syslog`: docker-mailserver writes syslog lines
# ("<ISO time> <host> postfix/smtpd[pid]: ..."), so the stock syslog-logs
# parser sets the program and both the postfix and dovecot parsers match. The
# DaemonSet labelled every mail line `program: postfix` or `program: dovecot`,
# which the postfix parser never matched, so postfix scenarios never ran.
#
# The datasource reads every container of a selected pod. Traefik's
# quic-socket-metrics sidecar and the mailserver's unbound container add a few
# unparsed lines; nothing in them matches a parser.
#
# The machine "pods" is registered by the crowdsec-reconciler Deployment with
# the password from Vault secret/platform crowdsec_pods_agent_password, as for
# the journals agent. The pod carries the label type=agent: the Prometheus job
# crowdsec-agent, the reconciler's IPv6 ban widener and the blocklist import
# select it by that label.
#
# It is the only reader of these logs, so while it restarts (Recreate) no HTTP
# or mail detection runs, and the lines written meanwhile are not read.

locals {
  agent_pod_log_sources = {
    traefik = {
      namespace = "traefik"
      selector  = "app.kubernetes.io/name=traefik"
      type      = "traefik"
    }
    mailserver = {
      namespace = "mailserver"
      selector  = "app=mailserver"
      type      = "syslog"
    }
  }
  agent_acquisition = join("---\n", [for s in values(local.agent_pod_log_sources) : yamlencode({
    source    = "kubernetes"
    namespace = s.namespace
    selector  = s.selector
    labels    = { type = s.type }
  })])
  agent_simulation = "simulation: false\nexclusions: []\n"
}

resource "kubernetes_config_map" "crowdsec_agent" {
  metadata {
    name      = "crowdsec-agent-acquisition"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
  data = {
    "kubernetes.yaml" = local.agent_acquisition
    "simulation.yaml" = local.agent_simulation
  }
}

resource "kubernetes_service_account" "crowdsec_agent" {
  metadata {
    name      = "crowdsec-agent-logs"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
}

# The datasource lists and watches pods and reads pods/log, in each source
# namespace only.
resource "kubernetes_role" "crowdsec_agent_logs" {
  for_each = local.agent_pod_log_sources
  metadata {
    name      = "crowdsec-agent-logs"
    namespace = each.value.namespace
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/log"]
    verbs      = ["get"]
  }
}

resource "kubernetes_role_binding" "crowdsec_agent_logs" {
  for_each = local.agent_pod_log_sources
  metadata {
    name      = "crowdsec-agent-logs"
    namespace = each.value.namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.crowdsec_agent_logs[each.key].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.crowdsec_agent.metadata[0].name
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
}

resource "kubernetes_manifest" "crowdsec_agent_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "crowdsec-pods-agent"
      namespace = kubernetes_namespace.crowdsec.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "crowdsec-pods-agent"
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "platform"
          property = "crowdsec_pods_agent_password"
        }
      }]
    }
  }
}

resource "kubernetes_deployment" "crowdsec_agent" {
  metadata {
    name      = "crowdsec-agent-logs"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      "app.kubernetes.io/name" = "crowdsec-agent-logs"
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
        "app.kubernetes.io/name" = "crowdsec-agent-logs"
      }
    }
    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "crowdsec-agent-logs"
          "k8s-app"                = "crowdsec"
          type                     = "agent"
          tier                     = var.tier
        }
        # subPath mounts never hot-update, so a change to any mounted file
        # rolls the pod.
        annotations = {
          "checksum/acquisition"      = sha256(local.agent_acquisition)
          "checksum/simulation"       = sha256(local.agent_simulation)
          "checksum/whitelist"        = sha256(local.crowdsec_whitelist_yaml)
          "checksum/home-log-only"    = sha256(join("", [local.crowdsec_home_log_only_s00_yaml, local.crowdsec_home_log_only_s01_yaml]))
          "checksum/custom-scenarios" = sha256(jsonencode(local.crowdsec_custom_scenarios))
        }
      }
      spec {
        priority_class_name  = var.restart_group.class
        service_account_name = kubernetes_service_account.crowdsec_agent.metadata[0].name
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
          # The agent keeps no database; the emptyDir holds the hub's data files.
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
            value = "pods"
          }
          env {
            name = "AGENT_PASSWORD"
            value_from {
              secret_key_ref {
                name = "crowdsec-pods-agent"
                key  = "password"
              }
            }
          }
          env {
            name  = "COLLECTIONS"
            value = "crowdsecurity/traefik crowdsecurity/base-http-scenarios crowdsecurity/http-cve crowdsecurity/postfix crowdsecurity/dovecot"
          }
          # geoip-enrich arrives as a dependency of crowdsecurity/traefik.
          # Named here because viktor/distributed-crawl-range keys its buckets
          # on evt.Meta.SourceRange, which only this parser sets: a collection
          # reshuffle that dropped it would turn that scenario into a no-op.
          env {
            name  = "PARSERS"
            value = "crowdsecurity/geoip-enrich"
          }
          port {
            name           = "metrics"
            container_port = 6060
            protocol       = "TCP"
          }
          startup_probe {
            http_get {
              path = "/metrics"
              port = "metrics"
            }
            period_seconds    = 10
            failure_threshold = 30
          }
          liveness_probe {
            http_get {
              path = "/metrics"
              port = "metrics"
            }
            period_seconds  = 10
            timeout_seconds = 5
          }
          volume_mount {
            name       = "acquisition"
            mount_path = "/etc/crowdsec/acquis.d/kubernetes.yaml"
            sub_path   = "kubernetes.yaml"
            read_only  = true
          }
          volume_mount {
            name       = "acquisition"
            mount_path = "/etc/crowdsec/simulation.yaml"
            sub_path   = "simulation.yaml"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/lib/crowdsec/data"
          }
          # Each custom scenario replaces the hub file of the same name, when
          # there is one, which makes it an override rather than a duplicate.
          dynamic "volume_mount" {
            for_each = keys(local.crowdsec_custom_scenarios)
            content {
              name       = "custom-scenarios"
              mount_path = "/etc/crowdsec/scenarios/${volume_mount.value}"
              sub_path   = volume_mount.value
              read_only  = true
            }
          }
          volume_mount {
            name       = "whitelist"
            mount_path = "/etc/crowdsec/parsers/s02-enrich/whitelist.yaml"
            sub_path   = "whitelist.yaml"
            read_only  = true
          }
          # The crawl and rate-limit scenarios log only for the home address;
          # the others may ban it (main.tf, crowdsec_home_log_only_*).
          volume_mount {
            name       = "whitelist"
            mount_path = "/etc/crowdsec/postoverflows/s00-enrich/home-log-only-s00.yaml"
            sub_path   = "home-log-only-s00.yaml"
            read_only  = true
          }
          volume_mount {
            name       = "whitelist"
            mount_path = "/etc/crowdsec/postoverflows/s01-whitelist/home-log-only.yaml"
            sub_path   = "home-log-only.yaml"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            # One agent holds every bucket. A crawl once took a node's agent
            # past 512 MiB (2026-09-09, about 5,000 live buckets); 1 GiB is the
            # limit the busiest DaemonSet pod needed.
            limits = {
              memory = "1Gi"
            }
          }
        }
        volume {
          name = "acquisition"
          config_map {
            name = kubernetes_config_map.crowdsec_agent.metadata[0].name
          }
        }
        volume {
          name = "data"
          empty_dir {
            size_limit = "256Mi"
          }
        }
        volume {
          name = "custom-scenarios"
          config_map {
            name = kubernetes_config_map.crowdsec_custom_scenarios.metadata[0].name
          }
        }
        volume {
          name = "whitelist"
          config_map {
            name = kubernetes_config_map.crowdsec_whitelist.metadata[0].name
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
  depends_on = [kubernetes_manifest.crowdsec_agent_secret, kubernetes_role_binding.crowdsec_agent_logs]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].template[0].spec[0].dns_config]
  }
}
