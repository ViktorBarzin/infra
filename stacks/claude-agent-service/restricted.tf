# claude-agent-restricted: the same service for callers whose runs must not
# hold Viktor's rights (enforced-identity plan, step 6, 2026-11-15).
#
# The main deployment runs every job with a Vault token that reads all of
# secret/*, the infra git-crypt key, Viktor's GitHub and Forgejo tokens and
# write access across the cluster. Its callers included agents that read
# untrusted input with a shell: recruiter-triage reads recruiters' email,
# book-rescuer reads web pages. A prompt in that input could reach all of it.
# A token minted per run inside the same container would be within the run's
# reach too, so the rights are split by pod instead.
#
# This pod holds none of it: no Vault token or role, no git-crypt or sops key,
# no infra or GitHub token, and a ServiceAccount with no RBAC and no mounted
# token. It clones the public infra repo anonymously, so agents defined there
# (book-rescuer, payslip-extractor) still load. It keeps the shared bearer
# token api_bearer_token, so its callers only change their URL; the main pod
# takes admin_api_token, which only its own callers hold.
#
# Callers here: beads, ebooks, payslip-ingest, recruiter-responder, reels,
# tripit, wardrobe (photo tagging and outfit suggestions). The main pod keeps the fixer, its
# webhook receiver, tv's intake and fixers, and nextcloud-todos-exec.

locals {
  restricted_labels = {
    app = "claude-agent-restricted"
  }
}

resource "kubernetes_manifest" "restricted_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "claude-agent-restricted-secrets"
      namespace = kubernetes_namespace.claude_agent.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "claude-agent-restricted-secrets"
        # Merge keeps every key below and adds the agent pool's address
        # (specs/003-agent-pool). engineVersion and mergePolicy are set because
        # the kubernetes provider fails the update when ESO fills them in.
        template = {
          engineVersion = "v2"
          mergePolicy   = "Merge"
          data          = { ANTHROPIC_BASE_URL = local.agent_pool_url }
        }
      }
      data = [
        # This service's own Client key to the agent pool. Claude Code prefers
        # it over CLAUDE_CODE_OAUTH_TOKEN, which stays for rollback.
        { secretKey = "ANTHROPIC_AUTH_TOKEN", remoteRef = { key = "agent-pool", property = "client_key_claude_agent_service" } },
        { secretKey = "API_BEARER_TOKEN", remoteRef = { key = "claude-agent-service", property = "api_bearer_token" } },
        { secretKey = "CLAUDE_CODE_OAUTH_TOKEN", remoteRef = { key = "claude-agent-service", property = "claude_oauth_token" } },
        { secretKey = "REELS_TRENDING_TOKEN", remoteRef = { key = "claude-agent-service", property = "reels_trending_token" } },
        # POST /v1/datenight/scout, the Date Night app's Sunday scout run
        # (app/datenight_scout.py); the app's copy is secret/datenight scout_token.
        { secretKey = "DATENIGHT_SCOUT_TOKEN", remoteRef = { key = "claude-agent-service", property = "datenight_scout_token" } },
      ]
    }
  }
}

resource "kubernetes_service_account" "claude_agent_restricted" {
  metadata {
    name      = "claude-agent-restricted"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }
  automount_service_account_token = false
}

resource "kubernetes_deployment" "claude_agent_restricted" {
  metadata {
    name      = "claude-agent-restricted"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
    labels    = local.restricted_labels
  }

  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.restricted_labels
    }

    template {
      metadata {
        labels = local.restricted_labels
        # Env from the Secret is read at start only; this rolls the pod onto
        # the agent pool key once.
        annotations = {
          "agent-pool/client" = "claude-agent-service"
          # Kyverno holds the pod in an init container until Forgejo listens,
          # so git-init does not fail on a cold start.
          "dependency.kyverno.io/wait-for" = "forgejo.forgejo:80"
        }
      }

      spec {
        priority_class_name             = local.rg.class
        service_account_name            = kubernetes_service_account.claude_agent_restricted.metadata[0].name
        automount_service_account_token = false
        node_selector                   = local.image_node_selector

        image_pull_secrets {
          name = "registry-credentials"
        }

        security_context {
          run_as_user  = 1000
          run_as_group = 1000
          fs_group     = 1000
        }

        init_container {
          name    = "fix-perms"
          image   = "busybox:1.38@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5"
          command = ["sh", "-c", "mkdir -p /workspace/infra /persistent && chown -R 1000:1000 /workspace /persistent && chmod 0775 /workspace/infra /persistent"]
          security_context {
            run_as_user = 0
          }
          volume_mount {
            name       = "workspace"
            mount_path = "/workspace"
          }
          volume_mount {
            name       = "persistent"
            mount_path = "/persistent"
          }
          resources {
            requests = { memory = "32Mi" }
            limits   = { memory = "64Mi" }
          }
        }

        init_container {
          name    = "copy-claude-creds"
          image   = "busybox:1.38@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5"
          command = ["sh", "-c", "cp /secrets/claude/.credentials.json /home/agent/.claude/.credentials.json && chown 1000:1000 /home/agent/.claude/.credentials.json"]
          security_context {
            run_as_user = 0
          }
          volume_mount {
            name       = "claude-credentials-secret"
            mount_path = "/secrets/claude"
          }
          volume_mount {
            name       = "claude-home"
            mount_path = "/home/agent/.claude"
          }
          resources {
            requests = { memory = "32Mi" }
            limits   = { memory = "64Mi" }
          }
        }

        # The public infra repo, cloned with no credentials and left locked,
        # from Forgejo's in-cluster Service: the public URL failed these clones
        # with 502/503/504 during the 2026-12-30 cold starts.
        init_container {
          name  = "git-init"
          image = "${local.image}:${local.image_tag}"
          command = ["sh", "-c", <<-EOF
            set -e
            git config --global user.name "Claude Agent Service"
            git config --global user.email "claude-agent@viktorbarzin.me"
            git config --global --add safe.directory /workspace/infra
            if [ ! -d /workspace/infra/.git ]; then
              git clone http://forgejo.forgejo.svc.cluster.local/viktor/infra.git /workspace/infra
            fi
          EOF
          ]
          volume_mount {
            name       = "workspace"
            mount_path = "/workspace"
          }
          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { memory = "512Mi" }
          }
        }

        init_container {
          name  = "seed-agents"
          image = "${local.image}:${local.image_tag}"
          command = ["sh", "-c", <<-EOT
            set -e
            mkdir -p /workspace/.beads /workspace/scratch /home/agent/.claude/agents
            cp /usr/share/agent-seed/beads-metadata.json /workspace/.beads/metadata.json
            cp /usr/share/agent-seed/beads-task-runner.md /home/agent/.claude/agents/beads-task-runner.md
            cp /usr/share/agent-seed/recruiter-triage.md /home/agent/.claude/agents/recruiter-triage.md
            cp /usr/share/agent-seed/nextcloud-todos-planner.md /home/agent/.claude/agents/nextcloud-todos-planner.md
          EOT
          ]
          volume_mount {
            name       = "workspace"
            mount_path = "/workspace"
          }
          volume_mount {
            name       = "claude-home"
            mount_path = "/home/agent/.claude"
          }
          resources {
            requests = { memory = "32Mi" }
            limits   = { memory = "128Mi" }
          }
        }

        # uv and the Langfuse plugin's hook script (langfuse.tf). Last in the list so
        # the CI_SETS_IMAGE indices in ignore_changes stay where they are.
        init_container {
          name    = "install-uv"
          image   = local.uv_image
          command = local.install_uv_command
          volume_mount {
            name       = "uv-bin"
            mount_path = "/opt/uv/bin"
          }
          resources {
            requests = { memory = "32Mi" }
            limits   = { memory = "64Mi" }
          }
        }

        container {
          name  = "claude-agent-service"
          image = "${local.image}:${local.image_tag}"

          port {
            container_port = 8080
          }

          env_from {
            secret_ref {
              name = "claude-agent-restricted-secrets"
            }
          }
          env {
            name  = "WORKSPACE_DIR"
            value = "/workspace/infra"
          }
          env {
            name  = "MAX_CONCURRENCY"
            value = "10"
          }
          # The fixer loop is the main pod's: with an empty allowlist the
          # receiver here admits nothing.
          env {
            name  = "AFK_KILL_SWITCH"
            value = "true"
          }
          env {
            name  = "AFK_ALLOWLIST"
            value = ""
          }

          # Session viewer (langfuse.tf): the plugin's settings and the Agents
          # organisation's keys. Without the keys the plugin sends nothing.
          dynamic "env" {
            for_each = local.langfuse_env
            content {
              name  = env.key
              value = env.value
            }
          }
          env {
            name  = "LANGFUSE_USER_ID"
            value = "claude-agent-restricted"
          }
          env {
            name = "LANGFUSE_PUBLIC_KEY"
            value_from {
              secret_key_ref {
                name     = "claude-agent-langfuse-untrusted"
                key      = "LANGFUSE_PUBLIC_KEY"
                optional = true
              }
            }
          }
          env {
            name = "LANGFUSE_SECRET_KEY"
            value_from {
              secret_key_ref {
                name     = "claude-agent-langfuse-untrusted"
                key      = "LANGFUSE_SECRET_KEY"
                optional = true
              }
            }
          }

          liveness_probe {
            http_get {
              path = "/health"
              port = 8080
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }
          readiness_probe {
            http_get {
              path = "/health"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          volume_mount {
            name       = "workspace"
            mount_path = "/workspace"
          }
          volume_mount {
            name       = "persistent"
            mount_path = "/persistent"
          }
          volume_mount {
            name       = "claude-home"
            mount_path = "/home/agent/.claude"
          }
          volume_mount {
            name       = "uv-bin"
            mount_path = "/opt/uv/bin"
            read_only  = true
          }
          volume_mount {
            name       = "claude-managed-settings"
            mount_path = "/etc/claude-code"
            read_only  = true
          }

          resources {
            requests = {
              cpu    = "250m"
              memory = "512Mi"
            }
            limits = {
              memory = "2Gi"
            }
          }
        }

        volume {
          name = "workspace"
          empty_dir {}
        }
        volume {
          name = "persistent"
          empty_dir {}
        }
        volume {
          name = "claude-credentials-secret"
          secret {
            secret_name  = kubernetes_manifest.claude_credentials.manifest.spec.target.name
            default_mode = "0600"
          }
        }
        volume {
          name = "claude-home"
          empty_dir {}
        }
        volume {
          name = "uv-bin"
          empty_dir {}
        }
        volume {
          name = "claude-managed-settings"
          config_map {
            name = kubernetes_config_map.claude_managed_settings.metadata[0].name
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].labels["tier"],                             # stamped by Kyverno sync-tier-label-from-namespace
      spec[0].template[0].spec[0].container[0].image,         # CI_SETS_IMAGE: claude-agent-service/.woodpecker/deploy.yml
      spec[0].template[0].spec[0].init_container[2].image,    # CI_SETS_IMAGE
      spec[0].template[0].spec[0].init_container[3].image,    # CI_SETS_IMAGE
    ]
  }

  depends_on = [kubernetes_manifest.restricted_external_secret]
}

resource "kubernetes_service" "claude_agent_restricted" {
  metadata {
    name      = "claude-agent-restricted"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
    labels    = local.restricted_labels
    annotations = {
      "uptime.viktorbarzin.me/internal-monitor"      = "true"
      "uptime.viktorbarzin.me/internal-monitor-name" = "claude-agent-restricted"
      "uptime.viktorbarzin.me/internal-monitor-path" = "/health"
    }
  }
  spec {
    selector = local.restricted_labels
    port {
      port        = 8080
      target_port = 8080
    }
    type = "ClusterIP"
  }
}
