# A third Woodpecker agent with two workflow slots and the label builder=true.
#
# The gha-runner pipeline (viktor/gha-runner's .woodpecker/gha-runner.yml) asks for this label.
# The two chart agents never carry the label, so they never take a gha-runner
# workflow. This agent also takes ordinary unlabelled workflows when it is
# idle. Plan: docs/plans/2026-11-26-gha-quota-fallback.md.
#
# Until 2026-12-26 it had one slot, because Docker-in-Docker IO landed on the
# sdc spindle that also holds etcd, and fallback builds queued behind it (p90
# 33 minutes, 2026-12-23..26). Now image builds go to buildkitd
# (buildkitd.tf) and the gha-runner pipeline keeps the runner's work folder
# and Docker-in-Docker's data in memory (gha_runner_scratch.tf), so two run at
# once and the pipeline volume holds little more than a checkout.
#
# The chart (3.7.5) renders one agent StatefulSet with one set of env, so this
# agent is its own resource with the same settings as the chart agents.
resource "kubernetes_stateful_set_v1" "woodpecker_agent_builder" {
  metadata {
    name      = "woodpecker-agent-builder"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
    # Restart on a new agent_secret in woodpecker-secrets, like the chart agents.
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
    labels = {
      "app.kubernetes.io/name"     = "agent-builder"
      "app.kubernetes.io/instance" = "woodpecker"
      # Kyverno copies the namespace tier onto workloads; declared so plans stay clean.
      tier = local.tiers.edge
    }
  }
  spec {
    replicas     = 1
    service_name = "woodpecker-agent-builder"
    selector {
      match_labels = {
        "app.kubernetes.io/name"     = "agent-builder"
        "app.kubernetes.io/instance" = "woodpecker"
      }
    }
    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"     = "agent-builder"
          "app.kubernetes.io/instance" = "woodpecker"
        }
      }
      spec {
        priority_class_name  = local.rg.class
        service_account_name = "woodpecker-agent"
        security_context {
          fs_group = 1000
        }
        container {
          name  = "agent"
          image = "docker.io/woodpeckerci/woodpecker-agent:v3.19.0"
          env {
            name  = "WOODPECKER_SERVER"
            value = "woodpecker-server:9000"
          }
          env {
            name = "WOODPECKER_AGENT_SECRET"
            value_from {
              secret_key_ref {
                name = "woodpecker-secrets"
                key  = "agent_secret"
              }
            }
          }
          env {
            name  = "WOODPECKER_BACKEND"
            value = "kubernetes"
          }
          env {
            name  = "WOODPECKER_BACKEND_K8S_NAMESPACE"
            value = "woodpecker"
          }
          env {
            name  = "WOODPECKER_BACKEND_K8S_STORAGE_RWX"
            value = "false"
          }
          # The workspace of every workflow this agent runs: ci-scratch
          # (stacks/openebs-hostpath), a folder on the CI node that the
          # node's provisioner pod makes and deletes itself. On local-path
          # each claim started two helper pods. A gha-runner pipeline writes
          # about 2 MB here; the infra pipelines it also takes clone here.
          # From 2026-12-26 to 27 it was proxmox-lvm-sas, and that cost more
          # than it saved: formatting each new 40G volume wrote about 0.9 GB
          # to the SAS disk, and that class keeps a volume after its claim is
          # deleted (reclaimPolicy Retain), so every pipeline left one behind,
          # 53 in 4 hours. The size is a claim figure only; ci-scratch
          # enforces no quota.
          env {
            name  = "WOODPECKER_BACKEND_K8S_STORAGE_CLASS"
            value = "ci-scratch"
          }
          env {
            name  = "WOODPECKER_BACKEND_K8S_VOLUME_SIZE"
            value = "10G"
          }
          env {
            name  = "WOODPECKER_BACKEND_K8S_PULL_SECRET_NAMES"
            value = "registry-credentials"
          }
          env {
            name  = "WOODPECKER_BACKEND_K8S_POD_NODE_SELECTOR"
            value = local.ci_node_selector
          }
          env {
            name  = "WOODPECKER_MAX_WORKFLOWS"
            value = "2"
          }
          env {
            name  = "WOODPECKER_AGENT_LABELS"
            value = "builder=true"
          }
          env {
            name  = "WOODPECKER_KEEPALIVE_TIME"
            value = "10s"
          }
          env {
            name  = "WOODPECKER_CONNECT_RETRY_COUNT"
            value = "1"
          }
          port {
            name           = "http"
            container_port = 3000
          }
          # Same as the chart agents get from the namespace LimitRange.
          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
      }
    }
  }
  depends_on = [helm_release.woodpecker]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
    ]
  }
}
