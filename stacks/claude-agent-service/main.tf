locals {
  namespace = "claude-agent"
  # The agent pool (stacks/agent-pool, specs/003-agent-pool): every agent here
  # reaches Claude through it with this service's own Client key.
  agent_pool_url = "http://agent-pool.agent-pool.svc.cluster.local:8317"
  # Phase 3 cutover 2026-05-07 — see infra/docs/plans/2026-05-07-forgejo-registry-consolidation-plan.md.
  image     = "ghcr.io/viktorbarzin/claude-agent-service"
  image_tag = "latest"
  labels = {
    app = "claude-agent-service"
  }
  # Every pod that runs the claude-agent-service image (the three Deployments
  # and the fixer-tick and error-bridge CronJobs) lands on these nodes only.
  # The image is ~800 MB compressed, and each new build is unpacked once per
  # node that runs it, onto node root disks on the shared HDD pool. fixer-tick
  # alone runs every 10 minutes and used to visit every worker, so one build
  # was unpacked up to five times. Two nodes, so a drain of one leaves the
  # other. node2 and node4 had the most memory request headroom of the
  # workers once the CI pods (stacks/woodpecker, same two nodes) are counted;
  # node1 is the GPU node and its memory requests sit above 90%.
  image_nodes = ["k8s-node2", "k8s-node4"]
  # Built from the label resource, so every pod spec that uses it waits for
  # the label to exist on both nodes.
  image_node_selector = merge([for l in kubernetes_labels.image_nodes : l.labels]...)
}

# Labels only this one key; the nodes' other labels are left alone. The field
# manager must be unique to this resource: kubernetes_labels is a server-side
# apply, and under the default manager ("Terraform") each apply drops every
# node label another stack set with that same default (proxy's gateway label).
resource "kubernetes_labels" "image_nodes" {
  for_each      = toset(local.image_nodes)
  api_version   = "v1"
  kind          = "Node"
  field_manager = "tf-claude-agent-image-nodes"
  metadata {
    name = each.value
  }
  labels = {
    "claude-agent.viktorbarzin.me/image-node" = "true"
  }
}

# --- Namespace ---

resource "kubernetes_namespace" "claude_agent" {
  metadata {
    name = local.namespace
    labels = {
      tier                                    = local.tiers.aux
      "resource-governance/custom-limitrange" = "true"
      "resource-governance/custom-quota"      = "true"
      "restart-group"                         = "4-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# --- Secrets ---

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "claude-agent-secrets"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "claude-agent-secrets"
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
        {
          secretKey = "GITHUB_TOKEN"
          remoteRef = {
            key      = "viktor"
            property = "github_pat"
          }
        },
        {
          # Forgejo REPO-scoped PAT (read+write:repository) so the exec agent can
          # clone/branch/push Forgejo repos and open PRs via the API. The old
          # forgejo_push_token here was package-registry-scoped ONLY (no
          # read/write:repository), so git clone/push + the PR API silently 403'd.
          # secret/ci/global/forgejo_repo_token is viktor's git PAT (2026-07-25).
          # SECURITY: the shared claude-agent pod (all agents) can now clone/push
          # + open PRs on any Forgejo repo this PAT reaches — source-fixer needs
          # it to land tv source fixes on the canonical Forgejo master.
          secretKey = "FORGEJO_TOKEN"
          remoteRef = {
            key      = "ci/global"
            property = "forgejo_repo_token"
          }
        },
        {
          # The main pod's own token since 2026-11-15, held only by Viktor-tier
          # callers (the fixer, nextcloud-todos, the postmortem pipeline).
          # Everyone else holds api_bearer_token and reaches
          # claude-agent-restricted (restricted.tf).
          secretKey = "API_BEARER_TOKEN"
          remoteRef = {
            key      = "claude-agent-service"
            property = "admin_api_token"
          }
        },
        {
          # The fixer's own Forgejo identity: the `infra-agent` bot account's PAT
          # (write:repository + write:issue, minted 2026-08-25). Deliberately NOT
          # viktor's PAT — every comment, label, commit and close the fixer makes
          # is attributed to the bot, which is also what makes the webhook's loop
          # guard a one-line author check.
          secretKey = "FIXER_FORGEJO_TOKEN"
          remoteRef = {
            key      = "claude-agent-service"
            property = "forgejo_agent_token"
          }
        },
        {
          # HMAC secret shared with the Forgejo webhook on viktor/infra. Without
          # it the receiver refuses every delivery: an unsigned endpoint that
          # dispatches a cluster-write agent is not a state worth having.
          secretKey = "FIXER_WEBHOOK_SECRET"
          remoteRef = {
            key      = "claude-agent-service"
            property = "fixer_webhook_secret"
          }
        },
        {
          # The error runner's bearer token (error_runner.tf): the fixer hands
          # each Error run to that pod, and only this pod can submit there.
          secretKey = "FIXER_ERROR_RUNNER_TOKEN"
          remoteRef = {
            key      = "error-fixer"
            property = "api_bearer_token"
          }
        },
        {
          # Memory API key, so a run can recall what earlier runs learned and
          # record what it learned itself. Without it every run starts blind
          # about faults it has already diagnosed once.
          secretKey = "MEMORY_API_KEY"
          remoteRef = {
            key      = "claude-memory"
            property = "api_key"
          }
        },
        {
          # Doorbell publish token. This ntfy is NTFY_AUTH_DEFAULT_ACCESS=deny-all,
          # so an unauthenticated POST is a 403 and no escalation reaches anyone.
          # The token belongs to a dedicated `fixer` user with WRITE-ONLY access to
          # the single `fixer` topic — not the admin account.
          secretKey = "FIXER_NTFY_TOKEN"
          remoteRef = {
            key      = "claude-agent-service"
            property = "fixer_ntfy_token"
          }
        },
        {
          # Bearer token for POST /v1/intake/f1-report, the tv User report
          # intake (tv ADR-0038; the route path is defined in the
          # claude-agent-service code). Its own token so tv never holds the
          # /execute one; tv's copy is secret/tv reports_intake_token, the
          # same value.
          secretKey = "INTAKE_API_TOKEN"
          remoteRef = {
            key      = "claude-agent-service"
            property = "intake_api_token"
          }
        },
        {
          # Bearer token for POST /v1/reels/trending-songs, the Reels app's
          # weekly trending-songs lookup (app/reels_trending.py). Its own token
          # so the Reels worker, which parses untrusted media, never holds the
          # /execute one; the worker's copy is secret/reels trending_token, the
          # same value.
          secretKey = "REELS_TRENDING_TOKEN"
          remoteRef = {
            key      = "claude-agent-service"
            property = "reels_trending_token"
          }
        },
        {
          # Long-lived OAuth token (1-year) from `claude setup-token`.
          # Preferred over the short-lived .credentials.json — CLI picks this up and
          # skips the refresh flow entirely. Rotate yearly; alert 30d before expiry.
          secretKey = "CLAUDE_CODE_OAUTH_TOKEN"
          remoteRef = {
            key      = "claude-agent-service"
            property = "claude_oauth_token"
          }
        },
        {
          # The fixer reads Woodpecker pipeline status on ci.viktorbarzin.me
          # with this token (mapped to FIXER_WOODPECKER_TOKEN below). The pod
          # has no Vault CLI auth, so it ships as an env var (bd code-3o3).
          secretKey = "WOODPECKER_API_TOKEN"
          remoteRef = {
            key      = "ci/global"
            property = "woodpecker_api_token"
          }
        },
        {
          # Home Assistant MCP endpoint (community ha-mcp add-on on ha-sofia).
          # The URL embeds a secret path-token, so it ships as a secret, not a
          # literal. Referenced as ${HA_MCP_URL} by the project-scoped .mcp.json
          # in the infra repo root. Same Vault key OpenClaw uses
          # (secret/openclaw -> ha_sofia_mcp_url).
          secretKey = "HA_MCP_URL"
          remoteRef = {
            key      = "openclaw"
            property = "ha_sofia_mcp_url"
          }
        },
      ]
    }
  }
  depends_on = [kubernetes_namespace.claude_agent]
}

# Claude OAuth credentials (for claude -p). ESO copies them from Vault
# secret/claude-agent-service claude_credentials_json, so the stack state holds
# no value (ADR-0046).
resource "kubernetes_manifest" "claude_credentials" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "claude-credentials"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name     = "claude-credentials"
        template = { type = "Opaque" }
      }
      data = [{
        secretKey = ".credentials.json"
        remoteRef = {
          key      = "claude-agent-service"
          property = "claude_credentials_json"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.claude_agent]
}

# The Secret that the stack wrote before 2026-12-07. ESO adopted it with the
# same data; this forgets it without deleting it.
removed {
  from = kubernetes_secret.claude_credentials
  lifecycle {
    destroy = false
  }
}

# The alert fixer's escalation key (docs/architecture/alert-fixer.md). The
# fixer SSHes to wizard@10.0.10.10 with it, where authorized_keys locks it to
# the forced command /usr/local/bin/t3-escalate (playbooks/devvm.yml), which
# opens a T3 thread for Viktor. Private half: Vault secret/claude-agent-service
# alert_fixer_ssh_key; public half: secret/devvm-authorized-keys
# wizard-alert-fixer-escalate. Until the private half is in Vault this
# ExternalSecret does not sync and the pod mounts no key (the volume source is
# optional): polling and runs work, escalations fail and are counted.
resource "kubernetes_manifest" "alert_fixer_ssh" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "alert-fixer-ssh"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name     = "alert-fixer-ssh"
        template = { type = "Opaque" }
      }
      data = [{
        secretKey = "id_ed25519"
        remoteRef = {
          key      = "claude-agent-service"
          property = "alert_fixer_ssh_key"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.claude_agent]
}

# The devvm's ed25519 host key, so the escalation runs with
# StrictHostKeyChecking=yes. A public key, so plain config. It changes only
# when the devvm is rebuilt with new host keys; then replace it with
# `ssh-keyscan -t ed25519 10.0.10.10`, checked against the box's
# /etc/ssh/ssh_host_ed25519_key.pub.
resource "kubernetes_config_map" "alert_fixer_known_hosts" {
  metadata {
    name      = "alert-fixer-known-hosts"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }
  data = {
    known_hosts = "10.0.10.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILnOnBppXRmkmHYse/XgP/BKjpGUWh59c8LXqnsu2J8h\n"
  }
}

# git-crypt key for repo decryption. A Secret since 2026-11-15: as a
# ConfigMap every read-only role in the cluster could read it.
variable "git_crypt_key_path" {
  type        = string
  description = "The infra git-crypt key file in the common git dir; set by terragrunt.hcl."
}

resource "kubernetes_secret" "git_crypt_key" {
  metadata {
    name      = "git-crypt-key"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }
  binary_data = {
    "key" = filebase64(var.git_crypt_key_path)
  }
}

# --- RBAC ---

resource "kubernetes_service_account" "claude_agent" {
  metadata {
    name      = "claude-agent"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }
}

resource "kubernetes_cluster_role" "claude_agent" {
  metadata {
    name = "claude-agent"
  }

  rule {
    verbs      = ["get", "list", "watch"]
    api_groups = ["", "apps", "batch"]
    resources  = ["pods", "pods/log", "nodes", "events", "deployments", "services", "namespaces", "jobs", "cronjobs", "configmaps", "replicasets", "statefulsets", "daemonsets"]
  }

  rule {
    verbs      = ["patch", "update"]
    api_groups = ["apps"]
    resources  = ["deployments"]
  }

  rule {
    verbs      = ["create"]
    api_groups = [""]
    resources  = ["pods/exec"]
  }
}

resource "kubernetes_cluster_role_binding" "claude_agent" {
  metadata {
    name = "claude-agent"
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.claude_agent.metadata[0].name
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.claude_agent.metadata[0].name
  }
}

# -----------------------------------------------------------------------------
# claude-agent-exec — broad cluster WRITE for the executor agent
# -----------------------------------------------------------------------------
# Added 2026-06-04 for the nextcloud-todos-exec executor elevation. The
# existing `claude-agent` ClusterRole above stays as-is (read + patch
# deployments + pods/exec) — this is purely ADDITIVE.
#
# SECURITY — VERY BROAD, FLAG FOR REVIEW:
#   - This grants the SHARED claude-agent pod cluster-wide
#     get/list/watch/create/update/patch/delete across the common API groups
#     below. EVERY agent that runs on this pod inherits it.
#   - It explicitly includes core `secrets` (read+write, cluster-wide) and
#     rbac roles/rolebindings (create/update/delete) — i.e. the agent can
#     read any Secret in any namespace and grant itself further RBAC. That is
#     close to cluster-admin in blast radius, minus a few group wildcards.
#   - It intentionally does NOT bind the built-in `cluster-admin` ClusterRole,
#     so it lacks: arbitrary CRDs/apiextensions, clusterroles/clusterrolebindings
#     bind/escalate beyond what's listed, raw `*` on `*`. Viktor can widen to
#     `cluster-admin` by swapping the role_ref below if he decides the scoped
#     list is too restrictive.
# Terraform-managed cluster resources must still be changed via `scripts/tg
# apply` (CLAUDE.md Terraform-only rule) — this RBAC is for ad-hoc kubectl
# writes the exec agent needs, not a license to drift Terraform state.
resource "kubernetes_cluster_role" "claude_agent_exec" {
  metadata {
    name = "claude-agent-exec"
  }

  rule {
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
    api_groups = [""]
    resources  = ["pods", "pods/log", "pods/exec", "services", "configmaps", "secrets", "persistentvolumeclaims", "serviceaccounts", "namespaces", "events", "endpoints"]
  }

  rule {
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
    api_groups = ["apps"]
    resources  = ["deployments", "statefulsets", "daemonsets", "replicasets"]
  }

  rule {
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
    api_groups = ["batch"]
    resources  = ["jobs", "cronjobs"]
  }

  rule {
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
    api_groups = ["networking.k8s.io"]
    resources  = ["ingresses", "networkpolicies"]
  }

  rule {
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
    api_groups = ["rbac.authorization.k8s.io"]
    resources  = ["roles", "rolebindings"]
  }
}

resource "kubernetes_cluster_role_binding" "claude_agent_exec" {
  metadata {
    name = "claude-agent-exec"
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.claude_agent.metadata[0].name
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.claude_agent_exec.metadata[0].name
  }
}

# -----------------------------------------------------------------------------
# claude-agent-plan-read — read access for `scripts/tg plan` from the pod
# -----------------------------------------------------------------------------
# A plan refreshes every object a stack manages: CRDs, clusterroles,
# persistentvolumes, resourcequotas, and custom resources of any group
# (traefik middlewares, kyverno policies, CNPG clusters). The two roles above
# cover only the core, apps, batch, networking and rbac basics, so plans from
# the pod failed with "forbidden". Stacks add CRDs over time, so the rule is a
# wildcard read and not a list that falls behind. It adds no write, and
# secrets read is already granted by claude-agent-exec. Only the main pod's SA
# gets it: claude-agent-restricted and claude-agent-error-runner stay without
# RBAC. Viktor approved this read access on 2026-12-07.
resource "kubernetes_cluster_role" "claude_agent_plan_read" {
  metadata {
    name = "claude-agent-plan-read"
  }

  rule {
    verbs      = ["get", "list", "watch"]
    api_groups = ["*"]
    resources  = ["*"]
  }
}

resource "kubernetes_cluster_role_binding" "claude_agent_plan_read" {
  metadata {
    name = "claude-agent-plan-read"
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.claude_agent.metadata[0].name
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.claude_agent_plan_read.metadata[0].name
  }
}

# --- Storage ---
#
# The `workspace` volume in the deployment is intentionally emptyDir — agent
# jobs do fresh git clones each run, so a per-pod scratch dir on node disk
# is faster and isolated. The 10Gi `claude-agent-workspace-encrypted` PVC
# that previously sat next to this comment was created but never wired
# into the deployment (sat idle from 2026-04-15 to 2026-05-11).
#
# For cases where the agent DOES need to persist state across pod restarts
# (caches, ad-hoc outputs, anything that should survive a pod reschedule),
# `module.persistent` below provides a 5Gi NFS-backed RWX volume mounted
# at /persistent for state that should survive a pod reschedule. Since the
# service now runs jobs concurrently (bounded semaphore, no single-flight
# lock), agents sharing /persistent must use per-job paths to avoid races —
# per-job *workspaces* are isolated (own clone under /workspace/jobs/<id>),
# but /persistent is shared.
module "persistent" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "claude-agent-persistent"
  namespace          = kubernetes_namespace.claude_agent.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/claude-agent-persistent"
  storage            = "5Gi"
  storage_class_name = "nfs-pve"
}

# --- Deployment ---

resource "kubernetes_deployment" "claude_agent" {
  metadata {
    name      = "claude-agent-service"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
    labels    = local.labels
  }

  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.labels
    }

    template {
      metadata {
        labels = local.labels
        # Env from the Secret is read at start only; this rolls the pod onto
        # the agent pool key once.
        annotations = { "agent-pool/client" = "claude-agent-service" }
      }

      spec {
        service_account_name = kubernetes_service_account.claude_agent.metadata[0].name
        node_selector        = local.image_node_selector
        # Above the namespace's tier-4-aux. This pod runs the fixer and alert
        # fixer jobs as child processes, and it may run on k8s-node2 and
        # k8s-node4 only, the same two nodes as the Woodpecker step pods,
        # which run at tier-3-edge (400000). At tier-4-aux (200000) every CI
        # step that needed room preempted it: on 2026-12-20 23:40, 23:59 and
        # 00:00 UTC three pods were preempted by wp-* step pods on k8s-node4,
        # each killing any run in flight, and node2 (99% of memory requested)
        # had no room for the replacement, so it sat Pending 1h and fired
        # DeploymentReplicasMismatch. At equal priority CI cannot preempt it.
        # The restricted and error-runner pods stay tier-4-aux.
        priority_class_name = "tier-3-edge"

        image_pull_secrets {
          name = "registry-credentials"
        }

        security_context {
          run_as_user  = 1000
          run_as_group = 1000
          fs_group     = 1000
        }

        # Fix workspace ownership. Kubelet creates the Dockerfile WORKDIR
        # (/workspace/infra) inside the emptyDir as root:gid=fsGroup with
        # the setgid bit — uid 1000 can't write into it without explicit
        # chown + chmod. Pre-create so the path is guaranteed, then chown
        # recursively and chmod the infra subdir for safety.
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
            requests = {
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }

        # Copy Claude credentials to writable volume (CLI needs to refresh OAuth tokens)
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
            requests = {
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }

        # Init: clone repo + unlock git-crypt on first run
        init_container {
          name  = "git-init"
          image = "${local.image}:${local.image_tag}"
          command = ["sh", "-c", <<-EOF
            set -e

            # Configure git with HTTPS + PAT
            git config --global user.name "Claude Agent Service"
            git config --global user.email "claude-agent@viktorbarzin.me"
            git config --global --add safe.directory /workspace/infra
            git config --global url."https://$${GITHUB_TOKEN}@github.com/".insteadOf "git@github.com:"
            git config --global url."https://$${GITHUB_TOKEN}@github.com/".insteadOf "https://github.com/"

            # Authenticate git pushes/clones to Forgejo so the exec agent can
            # branch + push to open PRs on forgejo.viktorbarzin.me. The PR
            # itself is created via the Forgejo API (curl + $FORGEJO_TOKEN);
            # this rewrite only handles the git transport.
            if [ -n "$${FORGEJO_TOKEN}" ]; then
              git config --global url."https://$${FORGEJO_TOKEN}@forgejo.viktorbarzin.me/".insteadOf "https://forgejo.viktorbarzin.me/"
            fi

            # The FIXER pushes as ITSELF, not as viktor. A longer prefix wins in
            # git's insteadOf matching, so this narrows viktor/infra to the
            # infra-agent bot while every other Forgejo repo keeps the rule
            # above (the bot is a collaborator on viktor/infra only, so a
            # blanket switch would break the other agents on this pod).
            #
            # Attribution is the point: the bot already authors every comment,
            # label and close on an issue, and a commit pushed with someone
            # else's credential makes the audit trail say something untrue.
            # infra-agent is on master's push whitelist as of 2026-08-26.
            if [ -n "$${FIXER_FORGEJO_TOKEN}" ]; then
              git config --global url."https://infra-agent:$${FIXER_FORGEJO_TOKEN}@forgejo.viktorbarzin.me/viktor/infra".insteadOf "https://forgejo.viktorbarzin.me/viktor/infra"
            fi

            # Clone or update repo — from FORGEJO, which is canonical.
            #
            # This used to clone the GitHub MIRROR, and that silently threw away
            # an agent's work: a fix pushed to the mirror is downstream of
            # Forgejo, so the next Forgejo->GitHub sync force-overwrites it. The
            # 2026-08-28 drill caught it — the run committed c526d61f, pushed it
            # to github.com, reported success (the push really did exit 0), and
            # the commit is now on no branch anywhere. `ref #N` was wrong for the
            # same reason: it resolved against GitHub's issue numbers, not the
            # tracker the run was dispatched from.
            #
            # The credential lives in the remote URL rather than an insteadOf
            # rule, because git config set HERE belongs to the init container and
            # never reaches the container the agent runs in. That is also why the
            # rules above are inert for pushes; they are kept only for anything
            # the init container itself does.
            FORGEJO_ORIGIN="https://infra-agent:$${FIXER_FORGEJO_TOKEN}@forgejo.viktorbarzin.me/viktor/infra.git"
            if [ ! -d /workspace/infra/.git ]; then
              git clone "$${FORGEJO_ORIGIN}" /workspace/infra
            else
              cd /workspace/infra
              # Repoint an existing clone, so a pod that survives this change
              # stops pushing to the mirror.
              git remote set-url origin "$${FORGEJO_ORIGIN}"
              git fetch origin
              git reset --hard origin/master
            fi

            # Unlock git-crypt
            cd /workspace/infra
            git-crypt unlock /secrets/git-crypt/key || true
          EOF
          ]

          env_from {
            secret_ref {
              name = "claude-agent-secrets"
            }
          }

          volume_mount {
            name       = "workspace"
            mount_path = "/workspace"
          }
          volume_mount {
            name       = "git-crypt-key"
            mount_path = "/secrets/git-crypt"
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "256Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }
        }

        # Seed beads metadata + beads-task-runner agent into runtime volumes.
        # The Dockerfile stages these files at /usr/share/agent-seed/ (image
        # layer, never mounted). Both /workspace (PVC) and /home/agent/.claude
        # (emptyDir) are volume mounts that hide any image-layer content, so
        # the files have to be copied in at pod start. Also creates the
        # scratch directory the beads-task-runner rails expect.
        init_container {
          name  = "seed-beads-agent"
          image = "${local.image}:${local.image_tag}"
          command = ["sh", "-c", <<-EOT
            set -e
            mkdir -p /workspace/.beads /workspace/scratch /home/agent/.claude/agents
            cp /usr/share/agent-seed/beads-metadata.json /workspace/.beads/metadata.json
            cp /usr/share/agent-seed/beads-task-runner.md /home/agent/.claude/agents/beads-task-runner.md
            cp /usr/share/agent-seed/recruiter-triage.md /home/agent/.claude/agents/recruiter-triage.md
            cp /usr/share/agent-seed/nextcloud-todos-planner.md /home/agent/.claude/agents/nextcloud-todos-planner.md
            cp /usr/share/agent-seed/nextcloud-todos-exec.md /home/agent/.claude/agents/nextcloud-todos-exec.md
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
            requests = {
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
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

          # Wrap the image CMD so a Vault token is in place before any agent
          # runs `scripts/tg apply`. The `vault-token-refresher` sidecar
          # k8s-auth-logs-in (role=terraform-state) and writes the token to the
          # shared `vault-token` emptyDir at /vault/token; we symlink
          # $HOME/.vault-token → that file so `vault` / `scripts/tg` (which fall
          # through to ~/.vault-token when $VAULT_TOKEN is unset) pick it up.
          # NOTE: this duplicates the image's CMD (uvicorn line below) — if the
          # Dockerfile CMD changes, update this too. FLAG for review.
          command = ["/bin/sh", "-c", <<-EOF
            ln -sfn /vault/token "$HOME/.vault-token"
            exec python3 -m uvicorn app.main:app --host 0.0.0.0 --port 8080 --app-dir /srv
          EOF
          ]

          port {
            container_port = 8080
          }

          env_from {
            secret_ref {
              name = "claude-agent-secrets"
            }
          }

          env {
            name  = "WORKSPACE_DIR"
            value = "/workspace/infra"
          }

          # Soft-unbounded concurrency: this caps simultaneous agent runs;
          # excess calls queue FIFO rather than 409/503. Each run peaks ~0.5-1.5Gi
          # (claude + terraform), so this and the memory limit are sized together.
          env {
            name  = "MAX_CONCURRENCY"
            value = "10"
          }

          # Vault — so `scripts/tg apply` can fetch the Tier-1 PG backend
          # password + the broadened app-secret reads. The CLI + scripts/tg
          # fall through to $HOME/.vault-token (symlinked above) when
          # $VAULT_TOKEN is unset; VAULT_K8S_ROLE tells the refresher which
          # role to log in as.
          env {
            name  = "VAULT_ADDR"
            value = "http://vault-active.vault.svc.cluster.local:8200"
          }
          env {
            name  = "VAULT_K8S_ROLE"
            value = "terraform-state"
          }

          # ------------------------------------------------------------------ #
          # The fixer — a `broken` issue on Forgejo repairs itself.
          # docs: claude-agent-service/docs/2026-08-25-forgejo-fixer-design.md
          #
          # ARMED. Both gates are deliberate and independent (the loop ships
          # disabled): AFK_KILL_SWITCH must be false AND AFK_ALLOWLIST must name
          # the repo. Setting either back disables the fixer without touching
          # code — that is the global brake. The per-issue brake is the `paused`
          # label, which needs no deploy at all.
          # ------------------------------------------------------------------ #
          env {
            name  = "AFK_KILL_SWITCH"
            value = "false"
          }
          env {
            name  = "AFK_ALLOWLIST"
            value = "infra,tv,tripit,health,tasks,vpn-portal,priority-pass,offline-reader,nextcloud-todos,trip-reel,cloud,alexa-assistant"
          }
          env {
            name  = "AFK_READY_LABEL"
            value = "broken"
          }
          # Error runs (the error playbook) go to their own pod, never this one
          # (error_runner.tf). Unset, the fixer refuses Error issues.
          env {
            name  = "FIXER_ERROR_RUNNER_URL"
            value = "http://claude-agent-error-runner.${local.namespace}.svc.cluster.local:8080"
          }
          env {
            name  = "GLITCHTIP_URL"
            value = local.glitchtip_internal_url
          }

          # No budget or timeout ceiling on a fixer run (design decision 14): a
          # hard diagnosis is never truncated, and burn rate is bounded by the
          # per-repo lock — one run at a time — instead. Leaving
          # FIXER_MAX_BUDGET_USD / FIXER_TIMEOUT_SECONDS unset is what expresses
          # that; setting either puts a ceiling back.
          env {
            name  = "FIXER_FORGEJO_API"
            value = "https://forgejo.viktorbarzin.me/api/v1"
          }
          env {
            name  = "FIXER_FORGEJO_WEB"
            value = "https://forgejo.viktorbarzin.me"
          }
          env {
            name  = "FIXER_FORGEJO_OWNER"
            value = "viktor"
          }
          env {
            name  = "FIXER_BOT_ACTOR"
            value = "infra-agent"
          }
          env {
            name  = "FIXER_AGENT"
            value = "issue-responder"
          }
          # The homelab CLI reads these. Reachability verified from this pod:
          # loki.viktorbarzin.lan resolves and answers, claude-memory answers 200.
          env {
            name  = "MEMORY_API_URL"
            value = "https://claude-memory.viktorbarzin.me"
          }
          env {
            name  = "CLAUDE_MEMORY_API_URL"
            value = "https://claude-memory.viktorbarzin.me"
          }
          env {
            name = "CLAUDE_MEMORY_API_KEY"
            value_from {
              secret_key_ref {
                name = "claude-agent-secrets"
                key  = "MEMORY_API_KEY"
              }
            }
          }

          env {
            name  = "FIXER_NTFY_URL"
            value = "https://ntfy.viktorbarzin.me"
          }
          env {
            name  = "FIXER_NTFY_TOPIC"
            value = "fixer"
          }
          # The apply is the decisive CI stage for infra. app/fixer/ci.py reads
          # it from ConfigMap woodpecker/infra-last-applied (this pod's service
          # account reads ConfigMaps cluster-wide) and Forgejo's compare API
          # (FIXER_FORGEJO_TOKEN), and starts one Run now per unapplied commit
          # on Woodpecker repo 1 with the token below (ADR-0064).
          env {
            name  = "FIXER_WOODPECKER_URL"
            value = "http://woodpecker-server.woodpecker.svc.cluster.local"
          }
          env {
            name  = "FIXER_WOODPECKER_REPO_ID"
            value = "1"
          }
          env {
            name = "FIXER_WOODPECKER_TOKEN"
            value_from {
              secret_key_ref {
                name = "claude-agent-secrets"
                key  = "WOODPECKER_API_TOKEN"
              }
            }
          }

          # ------------------------------------------------------------------ #
          # The alert fixer: every firing warning and critical alert goes to
          # the alert-fixer agent (docs/architecture/alert-fixer.md, plan
          # docs/plans/2026-12-10-alert-fixer-design.md). On only in this pod.
          # ALERT_FIXER_ENABLED=0 stops it; one alert is switched off on
          # https://notify.viktorbarzin.me (Agent: off), read through
          # ALERT_FIXER_NOTIFY_URL. Its record is on /persistent.
          # ------------------------------------------------------------------ #
          env {
            name  = "ALERT_FIXER_ENABLED"
            value = "1"
          }
          env {
            name  = "ALERT_FIXER_NOTIFY_URL"
            value = "http://notify-adapter.notify.svc.cluster.local:8080"
          }
          env {
            name  = "ALERT_FIXER_PROMETHEUS_URL"
            value = "http://prometheus-server.monitoring.svc.cluster.local"
          }
          env {
            name  = "ALERT_FIXER_LOKI_URL"
            value = "http://loki.monitoring.svc.cluster.local:3100"
          }
          env {
            name  = "ALERT_FIXER_ALERTMANAGER_URL"
            value = "http://prometheus-alertmanager.monitoring.svc.cluster.local:9093"
          }
          env {
            name  = "ALERT_FIXER_SSH_KEY"
            value = "/secrets/alert-fixer-ssh/id_ed25519"
          }
          env {
            name  = "ALERT_FIXER_SSH_KNOWN_HOSTS"
            value = "/secrets/alert-fixer-ssh/known_hosts"
          }
          env {
            name  = "ALERT_FIXER_SSH_TARGET"
            value = "wizard@10.0.10.10"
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
            value = "claude-agent-service"
          }
          env {
            name = "LANGFUSE_PUBLIC_KEY"
            value_from {
              secret_key_ref {
                name     = "claude-agent-langfuse"
                key      = "LANGFUSE_PUBLIC_KEY"
                optional = true
              }
            }
          }
          env {
            name = "LANGFUSE_SECRET_KEY"
            value_from {
              secret_key_ref {
                name     = "claude-agent-langfuse"
                key      = "LANGFUSE_SECRET_KEY"
                optional = true
              }
            }
          }

          # NOTE on MCP: the HA MCP URL (secret — its path segment is the auth
          # token) arrives as env `HA_MCP_URL` via the claude-agent-secrets
          # ExternalSecret (env_from above), sourced from Vault
          # secret/openclaw -> ha_sofia_mcp_url. The project-scoped .mcp.json
          # in the infra repo root references it as ${HA_MCP_URL}. Paperless
          # MCP needs no token in-cluster (bearer is enforced only at the
          # Traefik ingress), so its in-cluster Service URL is a plain literal
          # in .mcp.json.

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

          # git-crypt key — each job re-unlocks its own clone, so the runtime
          # container (not just the git-init init container) needs the key.
          volume_mount {
            name       = "git-crypt-key"
            mount_path = "/secrets/git-crypt"
          }

          # Shared Vault token written by the vault-token-refresher sidecar.
          # Symlinked to $HOME/.vault-token by the container command above.
          volume_mount {
            name       = "vault-token"
            mount_path = "/vault"
          }

          # The alert fixer's escalation key and the devvm's host key.
          volume_mount {
            name       = "alert-fixer-ssh"
            mount_path = "/secrets/alert-fixer-ssh"
            read_only  = true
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

          # Burstable (tier-aux). Sized for ~10 concurrent agent runs at
          # ~0.5-1.5Gi each (see MAX_CONCURRENCY). No CPU limit per cluster
          # policy (CFS throttling); request only.
          # Limit 6Gi, the same as the Woodpecker apply step
          # (.woodpecker/default.yml), since 2026-12-26. At 3Gi a single
          # `scripts/tg plan` of stacks/monitoring OOM-killed the container:
          # tofu reached ~3.0 GB anon RSS on its own (kernel oom-kill lines on
          # k8s-node2), and CI's monitoring applies peak at ~3.3 GB working
          # set. Most alert rules live in that stack, so every alert-fixer
          # batch that planned it died ("the job was lost 4 times", 5
          # restarts in 8h) and took every other run in the pod with it.
          # The request stays 640Mi: node2 and node4 have little free
          # request room, and the limit does not count for scheduling.
          resources {
            requests = {
              cpu    = "1"
              memory = "640Mi"
            }
            limits = {
              memory = "6Gi"
            }
          }
        }

        # Sidecar: keep a fresh Vault token on disk for `scripts/tg apply`.
        # k8s-auth login (role=terraform-state) every 30 min — well inside the
        # 6-day token TTL — and write it to the shared `vault-token` emptyDir.
        # The main container symlinks $HOME/.vault-token at it. Mirrors the
        # estate k8s-auth-login pattern (infra/.woodpecker/default.yml "Vault
        # auth" step, woodpecker vault-sync sidecar).
        container {
          name  = "vault-token-refresher"
          image = "curlimages/curl:8.24.0"
          # No `set -e`: a transient Vault blip must NOT kill the refresh loop
          # (the stale token keeps working until its 6d TTL). curlimages/curl
          # is Alpine/busybox — has `sed`, no `jq`, so parse client_token with
          # sed. umask 077 so the token file is 0600.
          command = ["/bin/sh", "-c", <<-EOF
            umask 077
            while true; do
              SA_TOKEN=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)
              TOKEN=$(curl -s -X POST "$VAULT_ADDR/v1/auth/kubernetes/login" \
                -d "{\"role\":\"$VAULT_K8S_ROLE\",\"jwt\":\"$SA_TOKEN\"}" \
                | sed -n 's/.*"client_token":"\([^"]*\)".*/\1/p')
              if [ -n "$TOKEN" ]; then
                printf '%s' "$TOKEN" > /vault/token
                echo "$(date -u +%FT%TZ) refreshed vault token (role=$VAULT_K8S_ROLE)"
              else
                echo "$(date -u +%FT%TZ) ERROR: vault k8s login failed (role=$VAULT_K8S_ROLE)" >&2
              fi
              sleep 1800
            done
          EOF
          ]
          env {
            name  = "VAULT_ADDR"
            value = "http://vault-active.vault.svc.cluster.local:8200"
          }
          env {
            name  = "VAULT_K8S_ROLE"
            value = "terraform-state"
          }
          volume_mount {
            name       = "vault-token"
            mount_path = "/vault"
          }
          resources {
            requests = { cpu = "5m", memory = "16Mi" }
            limits   = { memory = "32Mi" }
          }
        }

        volume {
          name = "workspace"
          # Per-pod ephemeral scratch — agent does fresh git clones each
          # job, so node-disk emptyDir is faster than a network-backed PVC
          # and avoids RWO contention across the 3 replicas.
          empty_dir {}
        }

        volume {
          name = "persistent"
          persistent_volume_claim {
            claim_name = module.persistent.claim_name
          }
        }

        volume {
          name = "git-crypt-key"
          secret {
            secret_name = kubernetes_secret.git_crypt_key.metadata[0].name
          }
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

        # Owned by root, group 1000 (fsGroup): the agent user reads the key
        # through its group, and ssh accepts a key it does not own.
        volume {
          name = "alert-fixer-ssh"
          projected {
            default_mode = "0440"
            sources {
              secret {
                name     = "alert-fixer-ssh"
                optional = true
                items {
                  key  = "id_ed25519"
                  path = "id_ed25519"
                }
              }
            }
            sources {
              config_map {
                name = kubernetes_config_map.alert_fixer_known_hosts.metadata[0].name
                items {
                  key  = "known_hosts"
                  path = "known_hosts"
                }
              }
            }
          }
        }

        # Holds the Vault token the refresher sidecar mints; main container
        # symlinks $HOME/.vault-token at /vault/token. emptyDir (memory-backed
        # not required) — token is re-minted every 30 min and on pod restart.
        volume {
          name = "vault-token"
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
    ignore_changes = [spec[0].template[0].spec[0].dns_config,
      metadata[0].labels["tier"],                     # stamped by Kyverno sync-tier-label-from-namespace
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: first-party image, deployed by its own CI
      # The CI deploy (claude-agent-service/.woodpecker/deploy.yml) also sets
      # the image on the git-init and seed-beads-agent init containers
      # (init_container[2] and [3]; [0] and [1] are the pinned busybox ones).
      spec[0].template[0].spec[0].init_container[2].image, # CI_SETS_IMAGE
      spec[0].template[0].spec[0].init_container[3].image, # CI_SETS_IMAGE
      # set by `kubectl rollout restart`, the documented way to pick up a
      # rotated secret once no job is running
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],
    ] # KYVERNO_LIFECYCLE_V1
  }
}

# --- Service ---

resource "kubernetes_service" "claude_agent" {
  metadata {
    name      = "claude-agent-service"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
    labels    = local.labels
    annotations = {
      # This service has no ingress, so external-monitor-sync never sees it and
      # nothing in Uptime Kuma watched it. These annotations make
      # internal-monitor-sync create `[Internal] claude-agent-service`, probing
      # http://claude-agent-service.claude-agent.svc.cluster.local:8080/health
      # every 5 minutes. Same endpoint the kubelet probes, so a monitor going
      # red means the pod is failing its own readiness check.
      "uptime.viktorbarzin.me/internal-monitor"      = "true"
      "uptime.viktorbarzin.me/internal-monitor-name" = "claude-agent-service"
      "uptime.viktorbarzin.me/internal-monitor-path" = "/health"
      # The alert fixer's /metrics (alert_fixer_*, kept by the
      # kubernetes-service-endpoints allowlist in stacks/monitoring), read by
      # AlertFixerPollStale and AlertFixerBacklogStuck.
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "8080"
    }
  }

  spec {
    selector = local.labels

    port {
      port        = 8080
      target_port = 8080
    }

    type = "ClusterIP"
  }
}

# =============================================================================
# Token expiry monitor
# Long-lived CLAUDE_CODE_OAUTH_TOKEN values expire 1y after mint. We track
# mint timestamps here — on rotation, update the map below. A CronJob pushes
# the computed expiry_timestamp to Pushgateway, Prometheus alerts 30d out.
# =============================================================================
locals {
  claude_oauth_token_mint_epochs = {
    # unix seconds (UTC) — when `claude setup-token` finished minting
    "primary" = 1776528429 # 2026-04-18T12:07:09Z  (TOKEN2)
    "spare-1" = 1776528280 # 2026-04-18T12:04:40Z  (TOKEN1)
    "spare-2" = 1776528429 # 2026-04-18T12:07:09Z  (TOKEN2 — redundant w/ primary)
  }
  claude_oauth_token_ttl_seconds = 365 * 24 * 60 * 60
}

resource "kubernetes_config_map" "claude_oauth_expiry" {
  metadata {
    name      = "claude-oauth-expiry"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }
  data = {
    for path, mint in local.claude_oauth_token_mint_epochs :
    path => tostring(mint + local.claude_oauth_token_ttl_seconds)
  }
}

resource "kubernetes_cron_job_v1" "claude_oauth_expiry_monitor" {
  metadata {
    name      = "claude-oauth-expiry-monitor"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
  }
  spec {
    concurrency_policy            = "Replace"
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 1
    schedule                      = "17 */6 * * *" # every 6h at :17 past
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        ttl_seconds_after_finished = 300
        template {
          metadata {}
          spec {
            restart_policy = "OnFailure"
            container {
              name  = "push-expiry"
              image = "docker.io/curlimages/curl:8.24.0"
              command = ["/bin/sh", "-c", <<-EOT
                set -e
                PG='http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/claude-oauth-expiry-monitor'
                NOW=$(date +%s)
                PAYLOAD=''
                PAYLOAD="$${PAYLOAD}# HELP claude_oauth_token_expiry_timestamp Unix epoch when the CLAUDE_CODE_OAUTH_TOKEN for this path expires
                "
                PAYLOAD="$${PAYLOAD}# TYPE claude_oauth_token_expiry_timestamp gauge
                "
                for path in /mnt/expiry/*; do
                  name=$(basename "$path")
                  exp=$(cat "$path")
                  PAYLOAD="$${PAYLOAD}claude_oauth_token_expiry_timestamp{path=\"$name\"} $exp
                "
                done
                PAYLOAD="$${PAYLOAD}# HELP claude_oauth_expiry_monitor_last_push_timestamp Last time the expiry monitor pushed metrics
                "
                PAYLOAD="$${PAYLOAD}# TYPE claude_oauth_expiry_monitor_last_push_timestamp gauge
                "
                PAYLOAD="$${PAYLOAD}claude_oauth_expiry_monitor_last_push_timestamp $NOW
                "
                echo "$PAYLOAD"
                echo "$PAYLOAD" | curl -sS --data-binary @- "$PG"
                echo "pushed at $NOW"
              EOT
              ]
              volume_mount {
                name       = "expiry"
                mount_path = "/mnt/expiry"
              }
              resources {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { memory = "64Mi" }
              }
            }
            volume {
              name = "expiry"
              config_map {
                name = kubernetes_config_map.claude_oauth_expiry.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# -----------------------------------------------------------------------------
# fixer-tick — the half of the fixer loop a webhook cannot do
# -----------------------------------------------------------------------------
# The webhook dispatches immediately when the repo is free. This tick covers the
# two things it cannot: DRAINING a `broken` issue that arrived while a run held
# the per-repo lock, and FOLLOWING a pushed commit through CI — turning a red
# pipeline into a corrective turn (fix forward, never revert).
#
# It holds no state. What is in flight is the `agent-in-progress` label on the
# issue, and where each run got to is a hidden footer on its own comment, so a
# tick in a fresh pod resumes exactly where the last one stopped.
#
# Design: claude-agent-service/docs/2026-08-25-forgejo-fixer-design.md
#
# concurrency_policy Forbid: two ticks would race on the same lock and could
# double-dispatch. A skipped tick costs at most one interval of latency.
resource "kubernetes_cron_job_v1" "fixer_tick" {
  metadata {
    name      = "fixer-tick"
    namespace = kubernetes_namespace.claude_agent.metadata[0].name
    labels    = local.labels
  }

  spec {
    # OVERNIGHT FREEZE, 2026-09-13 (Viktor). Set back to false to resume.
    # Committed so an unattended Woodpecker apply cannot re-arm the fixer while
    # the authentik cleanup is outstanding. During the outage the embedded
    # outpost Deployment took 11 pod-template writes between 23:59:10 and
    # 00:57:10, and NINE of them came from
    # system:serviceaccount:claude-agent:claude-agent (apiserver audit log) —
    # each one opening another window where a pod was in Service Endpoints
    # before its proxy bound :9000. This tick is the dispatcher for that
    # identity's autonomous repair runs. Narrowing its RBAC is bead code-7u62
    # and needs Viktor's call on scope; this is the reversible hold until then.
    # Plan: https://pages.viktorbarzin.me/2026-09-13-authentik-outage-recovery.html
    suspend                       = false
    schedule                      = "*/10 * * * *" # was */2 until 2026-11-03: 723 pods/day on the IOPS-bound sdc. Queued-issue draining and CI follow-up now wait up to 10 min; webhook dispatch is unaffected.
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    starting_deadline_seconds     = 60

    job_template {
      metadata {}
      spec {
        backoff_limit              = 0
        ttl_seconds_after_finished = 600
        template {
          metadata {
            # NOT local.labels. Those are the Service's selector, and a tick pod
            # has no readiness probe, so while it runs it is a Ready endpoint of
            # the very Service it calls: about half its requests went to itself,
            # where nothing listens on 8080, and came back "Connection refused"
            # (309 of 713 watch ticks read turn=unknown over 2026-09-22/23).
            # Anything else calling the Service in those seconds could be
            # refused the same way.
            labels = {
              app = "fixer-tick"
            }
          }
          spec {
            restart_policy       = "Never"
            service_account_name = kubernetes_service_account.claude_agent.metadata[0].name
            node_selector        = local.image_node_selector
            container {
              name  = "tick"
              image = "${local.image}:${local.image_tag}"
              # The app is baked at /srv (the server runs uvicorn --app-dir /srv),
              # so a bare `python3 -m app.fixer.tick` from / cannot import it.
              working_dir = "/srv"
              command     = ["python3", "-m", "app.fixer.tick"]

              # Every FIXER_*/AFK_* value and both secrets come from the same
              # places the service itself reads them, so the tick and the
              # webhook can never disagree about the trigger label, the bot
              # identity, or whether the loop is armed.
              env_from {
                secret_ref {
                  name = "claude-agent-secrets"
                }
              }
              env {
                name  = "FIXER_SERVICE_URL"
                value = "http://claude-agent-service.${local.namespace}.svc.cluster.local:8080"
              }
              env {
                name  = "AFK_KILL_SWITCH"
                value = "false"
              }
              env {
                name  = "AFK_ALLOWLIST"
                value = "infra,tv,tripit,health,tasks,vpn-portal,priority-pass,offline-reader,nextcloud-todos,trip-reel,cloud,alexa-assistant"
              }
              env {
                name  = "AFK_READY_LABEL"
                value = "broken"
              }
              env {
                name  = "FIXER_ERROR_RUNNER_URL"
                value = "http://claude-agent-error-runner.${local.namespace}.svc.cluster.local:8080"
              }
              env {
                name  = "GLITCHTIP_URL"
                value = local.glitchtip_internal_url
              }
              env {
                name  = "FIXER_FORGEJO_API"
                value = "https://forgejo.viktorbarzin.me/api/v1"
              }
              env {
                name  = "FIXER_FORGEJO_WEB"
                value = "https://forgejo.viktorbarzin.me"
              }
              env {
                name  = "FIXER_FORGEJO_OWNER"
                value = "viktor"
              }
              env {
                name  = "FIXER_BOT_ACTOR"
                value = "infra-agent"
              }
              env {
                name  = "FIXER_AGENT"
                value = "issue-responder"
              }
              env {
                name  = "FIXER_NTFY_URL"
                value = "https://ntfy.viktorbarzin.me"
              }
              env {
                name  = "FIXER_NTFY_TOPIC"
                value = "fixer"
              }
              env {
                name  = "FIXER_WOODPECKER_URL"
                value = "http://woodpecker-server.woodpecker.svc.cluster.local"
              }
              env {
                name  = "FIXER_WOODPECKER_REPO_ID"
                value = "1"
              }
              env {
                name = "FIXER_WOODPECKER_TOKEN"
                value_from {
                  secret_key_ref {
                    name = "claude-agent-secrets"
                    key  = "WOODPECKER_API_TOKEN"
                  }
                }
              }

              resources {
                requests = { cpu = "20m", memory = "64Mi" }
                limits   = { memory = "192Mi" }
              }

              # The tick reads and writes the same run state the service does:
              # run logs under /persistent/fixer-runs, and any cross-tick marker
              # a watch needs. Each tick is a fresh pod, so a path that is not
              # on this volume does not survive to the next tick. The claim is
              # RWX, so mounting it here alongside the Deployment is fine.
              volume_mount {
                name       = "persistent"
                mount_path = "/persistent"
              }
            }

            volume {
              name = "persistent"
              persistent_volume_claim {
                claim_name = module.persistent.claim_name
              }
            }
          }
        }
      }
    }
  }
}
