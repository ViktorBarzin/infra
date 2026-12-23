# Session viewer (specs/006-session-viewer, sources.agents; ADR-0057): every
# Claude Code run in the three Deployments of this stack sends its session to
# Langfuse, into the Agents organisation. The fixer and the alert fixer run as
# child processes of the main pod and Error runs run in the error runner, so
# the three Deployments cover the fixer's jobs too; fixer-tick and
# error-bridge run no Claude Code.
#
# How it works: Claude Code reads /etc/claude-code/managed-settings.json, which
# registers the Langfuse plugin's marketplace (GitHub, pinned to the commit tag
# v1.2.2 named when it was reviewed, the same commit the devvm checks out in
# playbooks/devvm.yml) and force-enables the plugin. With
# CLAUDE_CODE_SYNC_PLUGIN_INSTALL=1 a `claude -p` run waits for the install,
# which clones the marketplace into ~/.claude/plugins (the claude-home
# emptyDir) once per pod. The plugin's Stop and SessionEnd hooks run `uv run
# --script`, so the install-uv init container copies a pinned uv into
# /opt/uv/bin and PATH puts it first; uv fetches the hook's langfuse dependency
# (langfuse>=4.7,<5 in the script's header) from PyPI once per pod into
# ~/.cache/uv. UV_EXCLUDE_NEWER keeps that resolution to releases published
# before the plugin commit, so a new or hijacked langfuse or OpenTelemetry
# release never reaches these pods. Bump the commit and its date together, on
# purpose: the hook runs unattended next to the git-crypt key and the Vault
# token.
#
# The plugin traces only when both keys are set. The keys are Vault
# secret/langfuse public_key_agents and secret_key_agents, created by Viktor in
# the Langfuse UI after the viewer is deployed. Until then this ExternalSecret
# does not sync, the Secret does not exist, the env refs are optional, and the
# pods start and run as before. Env is read at start: once the keys are in
# Vault, `kubectl rollout restart` each Deployment when no job is running.
#
# Runs that scrub their environment (intake, reels-trending, datenight; they
# keep only PATH, HOME, LANG and the Claude credential) get no keys and send
# nothing. --setting-sources does not turn managed settings off, so the plugin
# loads in no-tools runs too; it adds hooks only, no tool, MCP server or slash
# command, so their init event still reports tools [] and mcp_servers [].

locals {
  # Claude-Observability-Plugin v1.2.2. The marketplace lists the plugin with
  # source "./", so pinning the marketplace commit pins the plugin. A commit SHA
  # as ref needs Claude Code 2.1.324 or later; the image ran 2.1.356 on
  # 2026-12-23.
  langfuse_plugin_commit      = "b1619f994240ad49de4a97caa01d7d7853944fc0"
  langfuse_plugin_commit_date = "2026-10-26T16:54:47Z"

  claude_managed_settings = {
    extraKnownMarketplaces = {
      # Keyed by the marketplace's own name in its marketplace.json.
      "langfuse-observability" = {
        source = {
          source = "github"
          repo   = "langfuse/Claude-Observability-Plugin"
          ref    = local.langfuse_plugin_commit
        }
        # Pinned to a commit: a moved tag or a refresh changes nothing.
        autoUpdate = false
      }
    }
    enabledPlugins = {
      "langfuse-observability@langfuse-observability" = true
    }
  }

  # Env every claude-agent-service container gets for the plugin, besides the
  # keys (optional Secret refs) and LANGFUSE_USER_ID (the Deployment's name).
  langfuse_env = {
    # The chart's web Service (release langfuse, stacks/langfuse), in-cluster:
    # no ingress, no Authentik in the way.
    LANGFUSE_BASE_URL = "http://langfuse-web.langfuse.svc.cluster.local:3000"
    # Garage is reachable inside the cluster only, so media upload is off.
    CC_LANGFUSE_CAPTURE_IMAGES      = "false"
    CLAUDE_CODE_SYNC_PLUGIN_INSTALL = "1"
    # The hook's PyPI dependencies as they stood at the pinned plugin commit
    # (resolves langfuse 4.18.0).
    UV_EXCLUDE_NEWER = local.langfuse_plugin_commit_date
    # The image's PATH (alpine default) with uv in front.
    PATH = "/opt/uv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  }

  # ghcr.io/astral-sh/uv:0.14.0-alpine; the alpine variant has a shell and cp,
  # the plain image is scratch with /uv only.
  uv_image = "ghcr.io/astral-sh/uv:0.14.0-alpine@sha256:790caf542e4feafeaf2e0bfcd0167d41ab8ce2931b6f9e5aa7c600387555752c"
}

resource "kubernetes_config_map" "claude_managed_settings" {
  metadata {
    name      = "claude-managed-settings"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }
  data = {
    "managed-settings.json" = jsonencode(local.claude_managed_settings)
  }
}

resource "kubernetes_manifest" "langfuse_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "claude-agent-langfuse"
      namespace = kubernetes_namespace.claude_agent.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "claude-agent-langfuse"
      }
      data = [
        { secretKey = "LANGFUSE_PUBLIC_KEY", remoteRef = { key = "langfuse", property = "public_key_agents" } },
        { secretKey = "LANGFUSE_SECRET_KEY", remoteRef = { key = "langfuse", property = "secret_key_agents" } },
      ]
    }
  }
}

# The restricted and error-runner pods read untrusted input, and a project key
# can read its project's traces through the public API. They get keys of a
# second project in the Agents organisation, so a prompt-injected run can read
# only traces of those two pods, never the main pod's fixer sessions.
resource "kubernetes_manifest" "langfuse_untrusted_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "claude-agent-langfuse-untrusted"
      namespace = kubernetes_namespace.claude_agent.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "claude-agent-langfuse-untrusted"
      }
      data = [
        { secretKey = "LANGFUSE_PUBLIC_KEY", remoteRef = { key = "langfuse", property = "public_key_agents_untrusted" } },
        { secretKey = "LANGFUSE_SECRET_KEY", remoteRef = { key = "langfuse", property = "secret_key_agents_untrusted" } },
      ]
    }
  }
}
