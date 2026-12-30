# glitchtip-ingest: the in-cluster door for error reports from Cloud Apps
# (plan docs/plans/2026-12-05-zero-setup-error-reports.md). Cloud's egress
# policy lets App, Worker and Cron pods reach this proxy and not GlitchTip
# itself, because Calico cannot filter paths: the proxy passes only the
# envelope, store and minidump endpoints, and limits each pod the way the
# public Ingest path (stacks/rybbit ingest_path.tf) limits each client.
# A Cloud App's server DSN is http://<key>@glitchtip-ingest.glitchtip.svc.cluster.local/<id>.

locals {
  ingest_labels     = { app = "glitchtip-ingest" }
  ingest_nginx_conf = <<-NGINX
    limit_req_zone $binary_remote_addr zone=per_pod:1m rate=20r/s;

    server {
      listen 8080;
      # Sentry SDKs send envelopes of up to 20 MiB with attachments; errors
      # without attachments are a few KiB.
      client_max_body_size 20m;

      location ~ ^/api/[0-9]+/(envelope|store|minidump)/$ {
        limit_req zone=per_pod burst=200 nodelay;
        limit_req_status 429;
        proxy_set_header Host glitchtip.glitchtip.svc.cluster.local;
        proxy_pass http://glitchtip.glitchtip.svc.cluster.local;
      }

      location = /healthz {
        access_log off;
        return 200;
      }

      location / {
        return 404;
      }
    }
  NGINX
}

resource "kubernetes_config_map" "ingest" {
  metadata {
    name      = "glitchtip-ingest"
    namespace = kubernetes_namespace.glitchtip.metadata[0].name
    labels    = local.ingest_labels
  }
  data = {
    "default.conf" = local.ingest_nginx_conf
  }
}

resource "kubernetes_deployment" "ingest" {
  metadata {
    name      = "glitchtip-ingest"
    namespace = kubernetes_namespace.glitchtip.metadata[0].name
    labels    = merge(local.ingest_labels, { tier = local.tiers.aux })
  }
  spec {
    replicas = 1
    selector {
      match_labels = local.ingest_labels
    }
    template {
      metadata {
        labels = local.ingest_labels
        # Roll the pod when the config changes.
        annotations = { "conf/sha" = sha256(local.ingest_nginx_conf) }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "nginx"
          image = "nginxinc/nginx-unprivileged:1.31.7-alpine"
          port {
            container_port = 8080
          }
          volume_mount {
            name       = "conf"
            mount_path = "/etc/nginx/conf.d"
            read_only  = true
          }
          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "96Mi" }
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds = 10
          }
        }
        volume {
          name = "conf"
          config_map {
            name = kubernetes_config_map.ingest.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "ingest" {
  metadata {
    name      = "glitchtip-ingest"
    namespace = kubernetes_namespace.glitchtip.metadata[0].name
    labels    = local.ingest_labels
  }
  spec {
    selector = local.ingest_labels
    port {
      name        = "http"
      port        = 80
      target_port = 8080
    }
  }
}
