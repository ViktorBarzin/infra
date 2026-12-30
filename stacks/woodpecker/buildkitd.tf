# One BuildKit daemon that builds every image of the homelab fallback runner
# (viktor/gha-runner's .woodpecker/gha-runner.yml). Plan: approved by Viktor 2026-12-26 (CI speed).
#
# Before it, each fallback build started a fresh BuildKit inside its own
# Docker-in-Docker, pulled the layer cache from GitHub's Actions cache over the
# home internet link, and uploaded it back afterwards: 1-5 minutes per image,
# about 3.4x the time of the same build on GitHub's runners. This daemon keeps
# its cache on local disk between builds, so nothing travels but the image
# push. A workflow uses it when GitHub dispatched it with runner=homelab:
# setup-buildx-action with driver remote and endpoint
# tcp://buildkitd.woodpecker.svc.cluster.local:1234, and no cache-from or
# cache-to (app-stack's template/.github/workflows/build.yml). Runs on GitHub's
# runners keep type=gha. When this daemon is down those builds fail and
# BuildkitdDown fires; there is no fallback to Docker-in-Docker by design.
#
# Only infra's own gha-runner step may connect (NetworkPolicy below): the
# daemon is privileged and its cache is shared by every repo it builds.
# The cache is rebuildable, so lvm-pvc-snapshot skips it (and with no
# snapshot, daily-backup has nothing to copy).

locals {
  buildkitd_labels = { "app.kubernetes.io/name" = "buildkitd" }
}

resource "kubernetes_config_map_v1" "buildkitd" {
  metadata {
    name      = "buildkitd-config"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  data = {
    # GC keeps the cache under 40 GB on the 60Gi volume, so the volume sits
    # near two thirds full and BuildkitdCacheNotCollected (85%) means GC has
    # stopped working. Base images come through the registry VM's
    # pull-through mirrors on the LAN; BuildKit falls back to the registry
    # itself when a mirror does not answer, which is how private ghcr base
    # images (the mirror holds no credentials) still resolve.
    "buildkitd.toml" = <<-EOT
      [worker.oci]
        enabled = true
        gc = true
        reservedSpace = "5GB"
        maxUsedSpace = "40GB"
        minFreeSpace = "10GB"

      [worker.containerd]
        enabled = false

      [registry."docker.io"]
        mirrors = ["10.0.20.10:5000"]
      [registry."ghcr.io"]
        mirrors = ["10.0.20.10:5010"]
      [registry."quay.io"]
        mirrors = ["10.0.20.10:5020"]
      [registry."10.0.20.10:5000"]
        http = true
      [registry."10.0.20.10:5010"]
        http = true
      [registry."10.0.20.10:5020"]
        http = true
    EOT
  }
}

# On the SAS pool, not the SSD: once warm a build mostly re-reads layers it
# has, and the slow part was the internet link, so the SSD would add wear for
# little gain (Viktor, 2026-12-26).
resource "kubernetes_persistent_volume_claim_v1" "buildkitd_cache" {
  metadata {
    name      = "buildkitd-cache"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-sas-cache"
    resources {
      requests = {
        storage = "60Gi"
      }
    }
  }
  wait_until_bound = false
}

resource "kubernetes_deployment_v1" "buildkitd" {
  metadata {
    name      = "buildkitd"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
    labels = merge(local.buildkitd_labels, {
      # Kyverno copies the namespace tier onto workloads; declared so plans stay clean.
      tier = local.tiers.edge
    })
  }
  spec {
    replicas = 1
    # The cache volume attaches to one node at a time, so the old pod must go
    # before the new one starts.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.buildkitd_labels
    }
    template {
      metadata {
        labels = local.buildkitd_labels
        annotations = {
          "checksum/config" = sha256(kubernetes_config_map_v1.buildkitd.data["buildkitd.toml"])
        }
      }
      spec {
        priority_class_name = local.rg.class
        # A CI node, as for every pipeline pod; not pinned to the builder
        # agent's node, whose memory requests leave room for two pipelines.
        node_selector = jsondecode(local.ci_node_selector)
        container {
          name  = "buildkitd"
          image = "docker.io/moby/buildkit:v0.35.2"
          args  = ["--addr", "tcp://0.0.0.0:1234", "--config", "/etc/buildkit/buildkitd.toml"]
          security_context {
            privileged = true
          }
          port {
            name           = "buildkit"
            container_port = 1234
          }
          readiness_probe {
            tcp_socket {
              port = 1234
            }
            period_seconds = 10
          }
          liveness_probe {
            exec {
              command = ["buildctl", "--addr", "tcp://127.0.0.1:1234", "debug", "workers"]
            }
            initial_delay_seconds = 20
            period_seconds        = 30
            timeout_seconds       = 10
          }
          resources {
            requests = {
              cpu    = "500m"
              memory = "1Gi"
            }
            limits = {
              memory = "6Gi"
            }
          }
          volume_mount {
            name       = "cache"
            mount_path = "/var/lib/buildkit"
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/buildkit"
            read_only  = true
          }
        }
        volume {
          name = "cache"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.buildkitd_cache.metadata[0].name
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.buildkitd.metadata[0].name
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
}

resource "kubernetes_service_v1" "buildkitd" {
  metadata {
    name      = "buildkitd"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  spec {
    selector = local.buildkitd_labels
    port {
      name        = "buildkit"
      port        = 1234
      target_port = 1234
    }
  }
}

# Only the run-jobs step of the Woodpecker repos that run the gha-runner
# pipeline (local.gha_runner_repo_ids in gha_runner_scratch.tf) reaches
# buildkitd.
# Every repo's pipelines run in this namespace, contributors' included, and
# none of them should get a privileged builder or write into the shared cache.
resource "kubernetes_network_policy_v1" "buildkitd" {
  metadata {
    name      = "buildkitd"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = local.buildkitd_labels
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        pod_selector {
          match_labels = {
            "woodpecker-ci.org/step" = "run-jobs"
          }
          match_expressions {
            key      = "woodpecker-ci.org/repo-id"
            operator = "In"
            values   = local.gha_runner_repo_ids
          }
        }
      }
      ports {
        port     = "1234"
        protocol = "TCP"
      }
    }
  }
}
