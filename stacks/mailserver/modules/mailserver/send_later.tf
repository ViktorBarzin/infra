# =============================================================================
# Send later: sends me@'s scheduled mail from its "Send Later" IMAP folder at
# the time written in each subject. Spec: specs/011-send-later/spec.md.
# The script ships as a ConfigMap, so a code change is one apply.
# =============================================================================

resource "kubernetes_config_map_v1" "send_later_code" {
  metadata {
    name      = "send-later-code"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    labels    = { app = "send-later" }
  }
  data = {
    "send_later.py" = file("${path.module}/send-later/send_later.py")
  }
}

# Renders only me@'s password out of the secret/platform mailserver_accounts
# JSON, the same way mailserver-probe-secrets takes spam@'s.
resource "kubernetes_manifest" "send_later_credentials" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "send-later-credentials"
      namespace = kubernetes_namespace.mailserver.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "send-later-credentials"
        template = {
          engineVersion = "v2"
          metadata = {
            annotations = { "reloader.stakater.com/match" = "true" }
          }
          data = {
            SEND_LATER_PASSWORD = "{{ .mailserver_accounts | fromJson | dig \"me@viktorbarzin.me\" \"\" }}"
          }
        }
      }
      data = [
        {
          secretKey = "mailserver_accounts"
          remoteRef = {
            key      = "platform"
            property = "mailserver_accounts"
          }
        },
      ]
    }
  }
}

resource "kubernetes_deployment_v1" "send_later" {
  metadata {
    name      = "send-later"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    labels = {
      app  = "send-later"
      tier = var.tier
    }
    annotations = {
      # Restart on a new me@ password (send-later-credentials carries match).
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    # Two pods on one mailbox could both send a due message.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = { app = "send-later" }
    }
    template {
      metadata {
        labels = { app = "send-later" }
        annotations = {
          # Python reads the script once at start, so a new script needs a new pod.
          "checksum/code" = filesha256("${path.module}/send-later/send_later.py")
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        # mail.viktorbarzin.me points at the in-cluster mailserver Service, so
        # IMAP and submission reach Dovecot and Postfix directly on their stock
        # ports and the certificate check still passes. Through OPNsense
        # HAProxy (what the name resolves to otherwise) an IDLE connection was
        # cut after 30 seconds by the frontend's default client timeout (the
        # frontends allow an hour since 2026-12-28; the direct path stays).
        host_aliases {
          ip        = kubernetes_service.mailserver.spec[0].cluster_ip
          hostnames = ["mail.viktorbarzin.me"]
        }
        # 65534 is nobody in the Alpine-based job-runtime image.
        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
        }
        container {
          name    = "send-later"
          image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
          command = ["python3", "/app/send_later.py"]
          env {
            # The certificate's name; host_aliases above maps it to the Service.
            name  = "SEND_LATER_HOST"
            value = "mail.viktorbarzin.me"
          }
          env {
            name  = "SEND_LATER_USER"
            value = "me@viktorbarzin.me"
          }
          env {
            name = "SEND_LATER_PASSWORD"
            value_from {
              secret_key_ref {
                name = "send-later-credentials"
                key  = "SEND_LATER_PASSWORD"
              }
            }
          }
          env {
            name  = "SEND_LATER_FOLDER"
            value = "Send Later"
          }
          env {
            name  = "SEND_LATER_FAILED_FOLDER"
            value = "Send Later/Failed"
          }
          env {
            name  = "SEND_LATER_METRICS_PORT"
            value = "9100"
          }
          env {
            name  = "PYTHONUNBUFFERED"
            value = "1"
          }
          port {
            name           = "metrics"
            container_port = 9100
          }
          # /healthz fails once the heartbeat is 5 minutes old (HEALTHY_FOR in
          # send_later.py); Dovecot's "* OK Still here" moves it every 2 minutes
          # while the service idles. Readiness takes a stuck pod out of the
          # Service within a minute, so SendLaterDown sees the heartbeat as
          # absent; liveness restarts it within 3 minutes, about 8 minutes after
          # the last heartbeat, before SendLaterDown fires at 15.
          readiness_probe {
            http_get {
              path = "/healthz"
              port = "metrics"
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            failure_threshold     = 2
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = "metrics"
            }
            initial_delay_seconds = 30
            period_seconds        = 60
            failure_threshold     = 3
          }
          resources {
            requests = {
              cpu    = "5m"
              memory = "32Mi"
            }
            # Sending a message at MAX_SIZE in send_later.py (25 MiB), including
            # the APPEND of its Sent copy, peaks near 195 MiB RSS; anything
            # bigger is never loaded.
            limits = {
              memory = "256Mi"
            }
          }
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }
          volume_mount {
            name       = "code"
            mount_path = "/app"
            read_only  = true
          }
        }
        volume {
          name = "code"
          config_map {
            name = kubernetes_config_map_v1.send_later_code.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_manifest.send_later_credentials]
}

# Prometheus scrapes it through the kubernetes-service-endpoints job, whose
# keep allowlist admits send_later_.+ (stacks/monitoring prometheus_chart_values.tpl).
resource "kubernetes_service_v1" "send_later" {
  metadata {
    name      = "send-later"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    labels    = { app = "send-later" }
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "9100"
    }
  }
  spec {
    type     = "ClusterIP"
    selector = { app = "send-later" }
    port {
      name        = "metrics"
      port        = 9100
      target_port = "metrics"
    }
  }
}
