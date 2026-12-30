# Warm pool — ONE always-ready worker so the first concurrent agent never pays a
# cold start (design D6). The broker claims it (patches chrome-pool/session) on
# acquire and returns it to standby (clears the label) on release; burst workers
# above this are broker-created bare Pods (files/broker/worker_pod.json).
#
# SELECTOR GOTCHA: the pod carries app=chrome-worker (so the broker's
# list_workers labelSelector finds warm + bare alike) BUT the Deployment selects
# on chrome-pool/role=warm ONLY — otherwise it would adopt the broker's bare
# burst pods (also app=chrome-worker) and delete them down to replicas=1.
#
# No activeDeadlineSeconds here (that's for the ephemeral bare pods). A stuck or
# wedged warm session is handled by the broker reaper (deletes a warm pod whose
# claim outlives the deadline → the Deployment recreates a fresh one). Container
# spec mirrors files/broker/worker_pod.json — keep them in sync.
resource "kubernetes_deployment" "worker_warm" {
  metadata {
    name      = "chrome-worker-warm"
    namespace = kubernetes_namespace.chrome_service.metadata[0].name
    labels    = merge(local.labels, { app = "chrome-worker", "chrome-pool/role" = "warm" })
  }
  spec {
    replicas = 1
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = 0 # stay within the pod quota; brief warm-gap on roll is fine
        max_unavailable = 1
      }
    }
    selector {
      match_labels = { "chrome-pool/role" = "warm" }
    }
    template {
      metadata {
        labels = { app = "chrome-worker", "chrome-pool/role" = "warm" }
      }
      spec {
        priority_class_name = local.rg.class
        image_pull_secrets {
          name = "registry-credentials"
        }
        security_context {
          run_as_user  = 1000
          run_as_group = 1000
          fs_group     = 1000
          seccomp_profile { type = "RuntimeDefault" }
        }
        container {
          name    = "chrome"
          image   = "ghcr.io/viktorbarzin/chrome-service-browser:07f7ed1e36e9f36bb140bca4f588bfc0a422d2bc"
          command = ["bash", "/scripts/worker_entrypoint.sh"]
          env {
            name  = "DISPLAY"
            value = ":99"
          }
          env {
            name  = "HOME"
            value = "/profile"
          }
          port {
            name           = "cdp"
            container_port = 9222
            protocol       = "TCP"
          }
          readiness_probe {
            # httpGet, NOT tcpSocket: cdp_bridge.py binds :9222 seconds before
            # Chrome finishes coming up on :9223, so a tcpSocket probe marks the
            # pod Ready while a CDP request still gets "Server disconnected
            # without sending a response" (the broker then hands out a worker
            # that can't serve). /json/version only 200s once Chrome truly
            # serves CDP through the bridge (infra#95). Keep in sync with
            # files/broker/worker_pod.json.
            http_get {
              path = "/json/version"
              port = 9222
            }
            initial_delay_seconds = 3
            period_seconds        = 3
            failure_threshold     = 30
          }
          resources {
            requests = { cpu = "250m", memory = "2Gi" }
            # CPU limit = the deliberate blast-radius exception (design D11): a
            # single-session browser pegging cores is always a bug.
            limits = { cpu = "4", memory = "4Gi" }
          }
          volume_mount {
            name       = "profile"
            mount_path = "/profile"
          }
          volume_mount {
            name       = "dshm"
            mount_path = "/dev/shm"
          }
          volume_mount {
            name       = "scripts"
            mount_path = "/scripts"
            read_only  = true
          }
        }
        volume {
          name = "profile"
          # In memory, not on the node disk: Chrome rewrites its metrics files
          # (BrowserMetrics-*.pma) and cache here all session long, about 1
          # write/s on the node's HDD-backed disk (docs/research/2026-12-29-
          # r730-host-io/nodes.md). A worker profile is about 120 MiB; 1Gi
          # caps it. The tmpfs counts against the 4Gi limit (the namespace's
          # LimitRange maximum): the 3-day peak working set was 1.6 GiB, so
          # 1Gi profile + 512Mi dshm still fit. Keep in sync with
          # files/broker/worker_pod.json.
          empty_dir {
            medium     = "Memory"
            size_limit = "1Gi"
          }
        }
        volume {
          name = "dshm"
          empty_dir {
            medium     = "Memory"
            size_limit = "512Mi"
          }
        }
        volume {
          name = "scripts"
          config_map {
            name         = kubernetes_config_map_v1.snapshot_scripts.metadata[0].name
            default_mode = "0555"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      # The image is pinned (matches the master's browser) and not ignored.
      # The tier label is stamped by the resource-governance policy.
      metadata[0].labels["tier"],
    ]
  }
}

# Who may open a pool worker's CDP port (infra#225). CDP has no authentication
# and a claimed worker holds the master's sign-in cookies, so 9222 admits only
# the broker (seed check, reset, FleetView thumbnails) and tv, the one in-cluster
# caller that dials a worker's podIP after /acquire (Goldmane trail, 2026-12-27).
# Covers the warm pod and the broker's bare burst pods alike (app=chrome-worker).
# Every other port is closed too, Xvfb's unauthenticated TCP display (:99, port
# 6099) included. The devvm CLI port-forwards pod/<worker>, which tunnels through
# the API server and is not subject to this policy; kubelet probes from the node
# are always admitted. emo's workers run in chrome-emo, under that namespace's
# own policy.
resource "kubernetes_network_policy_v1" "worker_ingress" {
  metadata {
    name      = "chrome-worker-ingress"
    namespace = kubernetes_namespace.chrome_service.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = { app = "chrome-worker" }
    }
    policy_types = ["Ingress"]
    ingress {
      ports {
        port     = 9222
        protocol = "TCP"
      }
      from {
        pod_selector {
          match_labels = { app = "chrome-broker" }
        }
      }
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "tv" }
        }
      }
    }
  }
}
