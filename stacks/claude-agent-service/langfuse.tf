# Session viewer (specs/006-session-viewer, sources.agents; ADR-0057): every
# Claude Code run in the three Deployments of this stack sends its session to
# Langfuse, into the Agents organisation. The fixer and the alert fixer run as
# child processes of the main pod and Error runs run in the error runner, so
# the three Deployments cover the fixer's jobs too; the fixer's ticks and
# error-bridge run no Claude Code.
#
# How it works: Claude Code reads /etc/claude-code/managed-settings.json, which
# adds a Stop and a SessionEnd hook. The install-uv init container copies a
# pinned uv into /opt/uv/bin and fetches the plugin's hook script
# (langfuse/Claude-Observability-Plugin hooks/langfuse_hook.py at the commit
# tag v1.2.2 named when it was reviewed, the same commit the devvm checks out
# in playbooks/devvm.yml), checked against its sha256. The hook runs that
# script through claude_hook_runner.py (scripts/session-viewer, mounted from
# this ConfigMap), which keeps each recorded LLM call to what is new since the
# previous step: the plugin as shipped puts the whole conversation so far into
# every call (store.shared-server). The runner also keeps each session's
# plugin state in a folder of its own under ~/.claude/state/langfuse/; here
# that is the claude-home emptyDir, so it goes with the pod. uv fetches the langfuse release the
# plugin's `langfuse>=4.7,<5` resolved to at that commit, once per pod into
# ~/.cache/uv, with UV_EXCLUDE_NEWER as a second fence, so a new or hijacked
# OpenTelemetry release never reaches these pods. Bump the commit, its sha256,
# its date and the langfuse version together, on purpose: the hook runs
# unattended next to the git-crypt key and the Vault token. A failed fetch
# leaves no script and the hook sends nothing; the pod starts as before.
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
# nothing. --setting-sources does not turn managed settings off, so the hook
# runs in no-tools runs too; it is a hook only, no tool, MCP server or slash
# command, so their init event still reports tools [] and mcp_servers [].
# The hook always exits 0 and discards its output: a Stop hook that exits 2
# would keep the run going.

locals {
  # Claude-Observability-Plugin v1.2.2: the commit, its date, the sha256 of
  # hooks/langfuse_hook.py at it, and the langfuse release its
  # `langfuse>=4.7,<5` resolves to as of that date.
  langfuse_plugin_commit      = "b1619f994240ad49de4a97caa01d7d7853944fc0"
  langfuse_plugin_commit_date = "2026-10-26T16:54:47Z"
  langfuse_plugin_hook_sha256 = "c6316bcef445b78e622d6f164c861074762fa479126e8f2751393c609bd192e9"
  langfuse_sdk_version        = "4.18.0"

  langfuse_plugin_hook = "/opt/uv/bin/langfuse_hook.py"
  langfuse_hook_command = join(" ", [
    "[ -f ${local.langfuse_plugin_hook} ] || exit 0; cd / &&",
    "uv run --no-config --no-project --quiet --python /usr/bin/python3",
    "--with langfuse==${local.langfuse_sdk_version}",
    "python -I /etc/claude-code/langfuse-claude-hook-runner.py ${local.langfuse_plugin_hook}",
    ">/dev/null 2>&1; exit 0",
  ])
  # 120 s: the first run in a pod installs langfuse, and a cut install leaves
  # a broken cached environment.
  langfuse_hook = [{ hooks = [{ type = "command", command = local.langfuse_hook_command, timeout = 120 }] }]
  claude_managed_settings = {
    hooks = {
      Stop       = local.langfuse_hook
      SessionEnd = local.langfuse_hook
    }
  }

  # The install-uv init container of the three Deployments: uv, then the
  # plugin's hook script, kept only if its sha256 matches.
  install_uv_command = ["sh", "-c", <<-EOT
    cp /usr/local/bin/uv /opt/uv/bin/uv
    f=${local.langfuse_plugin_hook}
    if wget -q -T 20 -O "$f.part" "https://raw.githubusercontent.com/langfuse/Claude-Observability-Plugin/${local.langfuse_plugin_commit}/hooks/langfuse_hook.py" &&
      echo "${local.langfuse_plugin_hook_sha256}  $f.part" | sha256sum -c -s; then
      mv "$f.part" "$f"
    else
      rm -f "$f.part"
      echo "Langfuse plugin hook not fetched or checksum wrong; sessions of this pod are not recorded"
    fi
  EOT
  ]

  # Env every claude-agent-service container gets for the plugin, besides the
  # keys (optional Secret refs) and LANGFUSE_USER_ID (the Deployment's name).
  langfuse_env = {
    # The chart's web Service (release langfuse, stacks/langfuse), in-cluster:
    # no ingress, no Authentik in the way.
    LANGFUSE_BASE_URL = "http://langfuse-web.langfuse.svc.cluster.local:3000"
    # Garage is reachable inside the cluster only, so media upload is off.
    CC_LANGFUSE_CAPTURE_IMAGES = "false"
    # The hook's PyPI dependencies as they stood at the pinned plugin commit.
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
    "managed-settings.json"          = jsonencode(local.claude_managed_settings)
    "langfuse-claude-hook-runner.py" = file("${path.root}/../../scripts/session-viewer/claude_hook_runner.py")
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
