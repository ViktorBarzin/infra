# =============================================================================
# Grafana ClickHouse datasource for the agent pool (datasource uid claude-sessions-ch)
# =============================================================================
# The "Agent pool limits" dashboard (dashboards/agent-pool-limits.json) reads
# claude.pool_requests in the claude-sessions ClickHouse (stacks/claude-sessions):
# one priced row per request through the Pool, plus each user's Claude Code and
# pi requests from before they joined it (source = 'transcript'), so its
# rolling 5h and 7d windows have history (specs/003-agent-pool, limits.history).
# The plan limits and the AgentPoolPlanLimit alert stay on Prometheus.
#
# CREDENTIAL: grafana_reader (stacks/claude-sessions files/users.xml), which may
# read claude.pool_requests and the session_id and project columns of
# claude.files, never transcript content; the reader profile caps each query
# at 120 s. Its password is Vault secret/claude-sessions#grafana_reader_password,
# mirrored into `monitoring` below and read through envFromSecrets in
# grafana_chart_values.yaml. The plugin is pinned there under plugins.
#
# FIRST APPLY: Reloader restarts Grafana when ESO updates this secret, not when
# ESO first creates it, so the first apply needs one Grafana restart.
# -----------------------------------------------------------------------------

resource "kubernetes_manifest" "grafana_claude_sessions_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "grafana-claude-sessions-creds"
      namespace = kubernetes_namespace.monitoring.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "grafana-claude-sessions-creds"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            CLAUDE_SESSIONS_GRAFANA_PASSWORD = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "claude-sessions"
          property = "grafana_reader_password"
        }
      }]
    }
  }
}

resource "kubernetes_config_map" "grafana_claude_sessions_datasource" {
  metadata {
    name      = "grafana-claude-sessions-datasource"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      grafana_datasource = "1"
    }
  }
  data = {
    "claude-sessions-datasource.yaml" = yamlencode({
      apiVersion = 1
      datasources = [{
        name   = "Claude sessions"
        type   = "grafana-clickhouse-datasource"
        uid    = "claude-sessions-ch"
        access = "proxy"
        jsonData = {
          host            = "clickhouse.claude-sessions.svc.cluster.local"
          port            = 8123
          protocol        = "http"
          username        = "grafana_reader"
          defaultDatabase = "claude"
        }
        secureJsonData = {
          password = "$__env{CLAUDE_SESSIONS_GRAFANA_PASSWORD}"
        }
        editable = false
      }]
    })
  }
  depends_on = [kubernetes_manifest.grafana_claude_sessions_external_secret]
}
