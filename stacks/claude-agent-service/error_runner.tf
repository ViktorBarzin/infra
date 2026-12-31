# claude-agent-error-runner: where the fixer's error playbook runs, and the
# daily Error bridge that feeds it (plan docs/plans/
# 2026-12-03-error-bridge-and-user-reports.md, architecture
# docs/architecture/glitchtip.md).
#
# An Error's message and stack trace can carry text a user typed, so the run
# that reads them must not hold Viktor's rights. It also must not share a pod
# with other agents that read untrusted input (claude-agent-restricted runs
# recruiter-responder on strangers' email): every process in a pod can read
# the pod's environment through /proc/1/environ, and this pod holds a token
# that pushes code. So the error runner is its own Deployment, built like
# restricted.tf: no Vault token, no cluster rights, no infra credentials. It
# holds four secrets, all from Vault secret/error-fixer except Claude's:
#
# - API_BEARER_TOKEN: its own, which only the main pod's fixer holds
#   (FIXER_ERROR_RUNNER_TOKEN), so nothing else can submit work here.
# - ERROR_FIXER_FORGEJO_TOKEN: Forgejo user error-fixer, a Write collaborator
#   of the 11 app repos only, never viktor/infra (stacks/forgejo-acl).
# - GLITCHTIP_TOKEN: the error-bridge GlitchTip account, to read the Error and
#   resolve it once the fix is live.
# - CLAUDE_CODE_OAUTH_TOKEN: to run Claude at all.

locals {
  error_runner_labels = {
    app = "claude-agent-error-runner"
  }
  glitchtip_internal_url = "http://glitchtip.glitchtip.svc.cluster.local"
}

resource "kubernetes_manifest" "error_runner_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "claude-agent-error-runner-secrets"
      namespace = kubernetes_namespace.claude_agent.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "claude-agent-error-runner-secrets"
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
        { secretKey = "API_BEARER_TOKEN", remoteRef = { key = "error-fixer", property = "api_bearer_token" } },
        { secretKey = "ERROR_FIXER_FORGEJO_TOKEN", remoteRef = { key = "error-fixer", property = "forgejo_token" } },
        { secretKey = "GLITCHTIP_TOKEN", remoteRef = { key = "error-fixer", property = "glitchtip_token" } },
        { secretKey = "CLAUDE_CODE_OAUTH_TOKEN", remoteRef = { key = "claude-agent-service", property = "claude_oauth_token" } },
      ]
    }
  }
}

resource "kubernetes_service_account" "claude_agent_error_runner" {
  metadata {
    name      = "claude-agent-error-runner"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }
  automount_service_account_token = false
}

resource "kubernetes_deployment" "claude_agent_error_runner" {
  metadata {
    name      = "claude-agent-error-runner"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
    labels    = local.error_runner_labels
  }

  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.error_runner_labels
    }

    template {
      metadata {
        labels = local.error_runner_labels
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
        service_account_name            = kubernetes_service_account.claude_agent_error_runner.metadata[0].name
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

        # The service expects a workspace; the public infra repo, cloned with
        # no credentials and left locked, from Forgejo's in-cluster Service as
        # in restricted.tf. The error
        # playbook clones the app repo it fixes into its own scratch directory.
        init_container {
          name  = "git-init"
          image = "${local.image}:${local.image_tag}"
          command = ["sh", "-c", <<-EOF
            set -e
            git config --global user.name "error-fixer"
            git config --global user.email "error-fixer@viktorbarzin.me"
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
              name = "claude-agent-error-runner-secrets"
            }
          }
          env {
            name  = "WORKSPACE_DIR"
            value = "/workspace/infra"
          }
          # The fixer allows 2 runs at once across every repo; this pod takes
          # no more than that.
          env {
            name  = "MAX_CONCURRENCY"
            value = "2"
          }
          env {
            name  = "GLITCHTIP_URL"
            value = local.glitchtip_internal_url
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
            value = "claude-agent-error-runner"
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
              memory = "3Gi"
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
    ]
  }

  depends_on = [kubernetes_manifest.error_runner_external_secret]
}

resource "kubernetes_service" "claude_agent_error_runner" {
  metadata {
    name      = "claude-agent-error-runner"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
    labels    = local.error_runner_labels
    annotations = {
      "uptime.viktorbarzin.me/internal-monitor"      = "true"
      "uptime.viktorbarzin.me/internal-monitor-name" = "claude-agent-error-runner"
      "uptime.viktorbarzin.me/internal-monitor-path" = "/health"
    }
  }
  spec {
    selector = local.error_runner_labels
    port {
      port        = 8080
      target_port = 8080
    }
    type = "ClusterIP"
  }
}

# -----------------------------------------------------------------------------
# error-bridge: once a day, files new and regressed production Errors from
# GlitchTip as Forgejo issues (claude-agent-service app/error_bridge). It
# writes only issues, labels and comments, as Forgejo user error-bot, and a
# note on each Error in GlitchTip. Its two tokens are Vault secret/error-bridge.
# Each run it also keeps one alert, "error-bridge burst", on every server
# project: 5 or more events in 10 minutes posts to Slack #alerts, through the
# webhook Alertmanager posts with (secret/platform alertmanager_slack_api_url).
# ERROR_BRIDGE_DRY_RUN=true prints what it would file and writes nothing;
# live since 2026-12-03, after a dry run that listed only real Errors.
# -----------------------------------------------------------------------------
resource "kubernetes_manifest" "error_bridge_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "error-bridge-secrets"
      namespace = kubernetes_namespace.claude_agent.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "error-bridge-secrets"
      }
      data = [
        { secretKey = "GLITCHTIP_TOKEN", remoteRef = { key = "error-bridge", property = "glitchtip_token" } },
        { secretKey = "ERROR_BOT_FORGEJO_TOKEN", remoteRef = { key = "error-bridge", property = "forgejo_token" } },
        { secretKey = "ERROR_BRIDGE_SLACK_WEBHOOK_URL", remoteRef = { key = "platform", property = "alertmanager_slack_api_url" } },
      ]
    }
  }
}

resource "kubernetes_cron_job_v1" "error_bridge" {
  metadata {
    name      = "error-bridge"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }

  spec {
    schedule                      = "0 6 * * *"
    timezone                      = "Europe/London"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    starting_deadline_seconds     = 3600

    job_template {
      metadata {}
      spec {
        backoff_limit              = 0
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = {
              app = "error-bridge"
            }
          }
          spec {
            priority_class_name             = local.rg.class
            restart_policy                  = "Never"
            automount_service_account_token = false
            node_selector                   = local.image_node_selector
            image_pull_secrets {
              name = "registry-credentials"
            }
            container {
              name        = "bridge"
              image       = "${local.image}:${local.image_tag}"
              working_dir = "/srv"
              command     = ["python3", "-m", "app.error_bridge"]
              env_from {
                secret_ref {
                  name = "error-bridge-secrets"
                }
              }
              env {
                name  = "GLITCHTIP_URL"
                value = local.glitchtip_internal_url
              }
              env {
                name  = "ERROR_BRIDGE_DRY_RUN"
                value = "false"
              }
              resources {
                requests = { cpu = "20m", memory = "64Mi" }
                limits   = { memory = "256Mi" }
              }
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: claude-agent-service/.woodpecker/deploy.yml
    ]
  }

  depends_on = [kubernetes_manifest.error_bridge_external_secret]
}
