# The fleet manager's worker (src/worker in the app repo), in a namespace of
# its own: ha-fleet-ops. It alone holds the admin keys. It claims one queued
# Request at a time from the app's database, runs the matching
# `homelab fleet ...` command, and polls `homelab fleet status --json` every
# 10 minutes into site_status, telling Slack #alerts what changed. It also
# reads the backup store (stacks/ha-fleet-backups) with its admin login,
# prunes old backups and writes backup_status, which the web app's /metrics
# turns into the HAFleetBackup* alerts' series.
#
# What it holds:
#   - Vault role ha-fleet-ops (stacks/vault ha_fleet.tf), logged in once per
#     CLI run with this namespace's service account token and revoked after;
#   - an unlocked infra checkout at /workspace/infra: the init container
#     clones it and unlocks it with the git-crypt key, and before each Request
#     the worker fetches master and resets to it, so `homelab tf apply
#     ha-fleet` never runs stale code;
#   - a permanent tailnet node tag:fleet-ops (the tailscale container), whose
#     state lives in the Secret ha-fleet-ops-tailscale;
#   - the Box SSH key (secret/ha-fleet/_ops), whose authorized_keys line on
#     each Box allows only `fleet-ops run|status|tunnel|history|reset`;
#   - the backup store's admin password (secret/ha-fleet-backups).
#
# The worker image is pinned here, not set by CI: the app repo's Woodpecker
# deploy may change only namespace ha-fleet. To roll a new worker, set
# local.worker_image_tag to the tag of a build that pushed
# ghcr.io/viktorbarzin/ha-fleet-manager-worker:<app sha>-<infra sha>, and
# apply. The image carries the `homelab` binary built from that infra commit,
# so a change to cli/fleet*.go needs a new worker build and a bump here too.

locals {
  worker_image_tag = "376c2a1f-a90cff88"
  worker_image     = "ghcr.io/viktorbarzin/ha-fleet-manager-worker:${local.worker_image_tag}"
  ops_namespace    = kubernetes_namespace.ops.metadata[0].name
  # ha-fleet-ops' restart group, chosen once: its label and the pods' PriorityClass (ADR-0066).
  rg_ops           = local.restart_groups.nice_to_have
  worker_labels    = { app = "ha-fleet-worker" }
  tailscale_secret = "ha-fleet-ops-tailscale"
  tailscale_socket = "/run/tailscale/tailscaled.sock"
}

resource "kubernetes_namespace" "ops" {
  metadata {
    name = "ha-fleet-ops"
    labels = merge({
      tier              = local.tiers.aux
      "istio-injection" = "disabled"
    }, local.rg_ops.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label.
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Bound by the Vault role ha-fleet-ops. Its only Kubernetes right is the
# tailscale state Secret below: stacks/ha-fleet has no Kubernetes resources.
resource "kubernetes_service_account" "ops" {
  metadata {
    name      = "ha-fleet-ops"
    namespace = local.ops_namespace
  }
}

# tailscaled keeps its node key in a Secret (--state=kube:<name>) and creates
# it on first start. Kubernetes cannot narrow create to one name.
resource "kubernetes_role" "tailscale_state" {
  metadata {
    name      = "ha-fleet-ops-tailscale"
    namespace = local.ops_namespace
  }
  rule {
    api_groups = [""]
    resources  = ["secrets"]
    verbs      = ["create"]
  }
  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    resource_names = [local.tailscale_secret]
    verbs          = ["get", "update", "patch"]
  }
}

resource "kubernetes_role_binding" "tailscale_state" {
  metadata {
    name      = "ha-fleet-ops-tailscale"
    namespace = local.ops_namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.tailscale_state.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.ops.metadata[0].name
    namespace = local.ops_namespace
  }
}

# The infra git-crypt key, as stacks/claude-agent-service and
# stacks/woodpecker get it: from the applying checkout's own key file in the
# common git dir (terragrunt.hcl), so the main checkout, CI and a `homelab work`
# worktree all apply it. ADR-0046 lists the key as a Residual secret; its Vault
# copy in secret/recovery is admin-only.
variable "git_crypt_key_path" {
  type        = string
  description = "The infra git-crypt key file in the common git dir; set by terragrunt.hcl."
}

resource "kubernetes_secret" "git_crypt_key" {
  metadata {
    name      = "git-crypt-key"
    namespace = local.ops_namespace
  }
  binary_data = {
    "key" = filebase64(var.git_crypt_key_path)
  }
}

resource "kubernetes_manifest" "worker_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ha-fleet-worker"
      namespace = local.ops_namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ha-fleet-worker"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        # The boot server's webhook: Slack #alerts.
        { secretKey = "SLACK_WEBHOOK_URL", remoteRef = { key = "ha-fleet/_boot", property = "SLACK_WEBHOOK_URL" } },
        { secretKey = "ssh_private_key", remoteRef = { key = "ha-fleet/_ops", property = "ssh_private_key" } },
        # The backup store (stacks/ha-fleet-backups): its address and the
        # admin login the worker reads sizes and prunes with, at /all/.
        { secretKey = "HA_FLEET_BACKUPS_URL", remoteRef = { key = "ha-fleet-backups", property = "url" } },
        { secretKey = "HA_FLEET_BACKUPS_ADMIN_PASSWORD", remoteRef = { key = "ha-fleet-backups", property = "admin_password" } },
      ]
    }
  }
}

# The app database's password (static role pg-ha-fleet), as the web app's
# ha-fleet-db-creds. The worker reads the file on every new connection, so a
# rotation needs no restart.
resource "kubernetes_manifest" "worker_db_creds" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ha-fleet-db-creds"
      namespace = local.ops_namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ha-fleet-db-creds"
        template = {
          data = {
            DB_PASSWORD = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = { key = "static-creds/pg-ha-fleet", property = "password" }
      }]
    }
  }
}

resource "kubernetes_deployment" "worker" {
  metadata {
    name      = "ha-fleet-worker"
    namespace = local.ops_namespace
    labels    = local.worker_labels
    annotations = {
      # Not ha-fleet-db-creds: the worker reads the password file on every new
      # connection, and a restart would cut a Request short.
      "secret.reloader.stakater.com/reload" = "ha-fleet-worker"
    }
  }

  spec {
    # One worker: the Request queue runs one command at a time, and one
    # tailnet node holds the tag:fleet-ops identity.
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.worker_labels
    }
    template {
      metadata {
        labels = local.worker_labels
      }
      spec {
        priority_class_name             = local.rg_ops.class
        service_account_name            = kubernetes_service_account.ops.metadata[0].name
        automount_service_account_token = true
        security_context {
          run_as_non_root        = true
          run_as_user            = 10001
          run_as_group           = 10001
          fs_group               = 10001
          fs_group_change_policy = "OnRootMismatch"
        }
        # SIGTERM stops the claiming and waits for the Request in hand. A
        # command stops after 30 minutes (COMMAND_TIMEOUT_MS), so the pod
        # waits that long before it is killed.
        termination_grace_period_seconds = 1860

        init_container {
          name  = "infra-checkout"
          image = local.worker_image
          command = ["/bin/sh", "-c", <<-EOT
            set -eu
            # The public repo on Forgejo, which is canonical. One commit deep:
            # the worker's fetch before each Request adds the new ones.
            if [ ! -d /workspace/infra/.git ]; then
              git clone --quiet --depth=1 --branch master \
                https://forgejo.viktorbarzin.me/viktor/infra.git /workspace/infra
            fi
            cd /workspace/infra
            git fetch --quiet origin master
            git reset --hard --quiet origin/master
            [ -f .git/git-crypt/keys/default ] || git-crypt unlock /secrets/git-crypt/key
            if head -c 10 config.tfvars | grep -q GITCRYPT; then
              echo "config.tfvars is still encrypted" >&2
              exit 1
            fi
            git log -1 --format='infra checkout at %h %s'
          EOT
          ]
          volume_mount {
            name       = "workspace"
            mount_path = "/workspace"
          }
          volume_mount {
            name       = "git-crypt-key"
            mount_path = "/secrets/git-crypt"
            read_only  = true
          }
          resources {
            requests = { cpu = "50m", memory = "128Mi" }
            limits   = { memory = "512Mi" }
          }
        }

        container {
          name  = "worker"
          image = local.worker_image

          env {
            name  = "DATABASE_URL"
            value = module.app.database_url
          }
          env {
            name  = "DATABASE_PASSWORD_FILE"
            value = "/secrets/db/password"
          }
          env {
            name  = "HOMELAB_CWD"
            value = "/workspace/infra"
          }
          env {
            name  = "HOMELAB_SYNC_BRANCH"
            value = "master"
          }
          env {
            name  = "VAULT_ADDR"
            value = local.vault_addr
          }
          env {
            name  = "VAULT_ROLE"
            value = "ha-fleet-ops"
          }
          env {
            name = "SLACK_WEBHOOK_URL"
            value_from {
              secret_key_ref {
                name = "ha-fleet-worker"
                key  = "SLACK_WEBHOOK_URL"
              }
            }
          }
          env {
            name = "HA_FLEET_BACKUPS_URL"
            value_from {
              secret_key_ref {
                name = "ha-fleet-worker"
                key  = "HA_FLEET_BACKUPS_URL"
              }
            }
          }
          env {
            name = "HA_FLEET_BACKUPS_ADMIN_PASSWORD"
            value_from {
              secret_key_ref {
                name = "ha-fleet-worker"
                key  = "HA_FLEET_BACKUPS_ADMIN_PASSWORD"
              }
            }
          }
          # The store's quota: quota_gib = 10 of the ha-fleet-backups bucket
          # in stacks/garage. The worker reports use against it.
          env {
            name  = "HA_FLEET_BACKUPS_QUOTA_BYTES"
            value = tostring(10 * 1024 * 1024 * 1024)
          }
          env {
            name  = "FLEET_SSH_KEY"
            value = "/secrets/ssh/id_ed25519"
          }
          # SSH to a Box goes through the userspace tailnet node next door.
          env {
            name  = "FLEET_SSH_PROXY"
            value = "tailscale --socket=${local.tailscale_socket} nc %h %p"
          }
          # The presence board that `homelab tf apply` claims stack:ha-fleet on.
          # The beads user has no password.
          env {
            name  = "PRESENCE_DSN"
            value = "mysql://beads@dolt.beads-server.svc.cluster.local:3306/beads"
          }
          # On the workspace volume, so providers download once per pod. The
          # image's /tmp/terraform-plugin-cache is root's.
          env {
            name  = "TF_PLUGIN_CACHE_DIR"
            value = "/workspace/plugin-cache"
          }

          volume_mount {
            name       = "workspace"
            mount_path = "/workspace"
          }
          volume_mount {
            name       = "db-password"
            mount_path = "/secrets/db"
            read_only  = true
          }
          volume_mount {
            name       = "ssh-key"
            mount_path = "/secrets/ssh"
            read_only  = true
          }
          volume_mount {
            name       = "tailscale"
            mount_path = "/run/tailscale"
          }

          # An apply of stacks/ha-fleet runs tofu with the cloudflare, vault,
          # forgejo and kubernetes providers.
          resources {
            requests = { cpu = "100m", memory = "512Mi" }
            limits   = { memory = "2Gi" }
          }
        }

        # A userspace tailnet node (no NET_ADMIN, no /dev/net/tun): the
        # worker reaches the Boxes through `tailscale nc`. On first start, or
        # when Headscale no longer knows the node, it mints one single-use
        # tag:fleet-ops key with the provisioner's Headscale API key
        # (secret/ha-fleet/_provisioner), as playbooks/devvm.yml does for the
        # devvm. The key never reaches git or a Terraform state.
        container {
          name  = "tailscale"
          image = local.worker_image
          command = ["/bin/sh", "-c", <<-EOT
            set -eu
            mkdir -p /run/tailscale/state
            tailscaled --tun=userspace-networking --socket="$TS_SOCKET" \
              --state="kube:$TS_STATE_SECRET" --statedir=/run/tailscale/state \
              --no-logs-no-support &
            tsd=$!
            trap 'kill "$tsd"' TERM INT
            ts() { tailscale --socket="$TS_SOCKET" "$@"; }
            state=""
            for _ in $(seq 1 60); do
              state=$(ts status --json 2>/dev/null | jq -r '.BackendState // empty' || true)
              case "$state" in Running|NeedsLogin|NeedsMachineAuth|Stopped) break ;; esac
              sleep 1
            done
            echo "tailscale: backend $state"
            if [ "$state" != "Running" ]; then
              jwt=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)
              vt=$(curl -sf -X POST "$VAULT_ADDR/v1/auth/kubernetes/login" \
                -d "{\"role\":\"$VAULT_ROLE\",\"jwt\":\"$jwt\"}" | jq -r .auth.client_token)
              prov=$(curl -sf -H "X-Vault-Token: $vt" "$VAULT_ADDR/v1/secret/data/ha-fleet/_provisioner")
              curl -sf -o /dev/null -X POST -H "X-Vault-Token: $vt" "$VAULT_ADDR/v1/auth/token/revoke-self" || true
              url=$(printf '%s' "$prov" | jq -r .data.data.headscale_url)
              apikey=$(printf '%s' "$prov" | jq -r .data.data.headscale_api_key)
              expires=$(date -u -d "@$(( $(date +%s) + 3600 ))" +%Y-%m-%dT%H:%M:%SZ)
              authkey=$(curl -sf -X POST "$${url%/}/api/v1/preauthkey" \
                -H "Authorization: Bearer $apikey" -H "Content-Type: application/json" \
                -d "{\"reusable\":false,\"ephemeral\":false,\"expiration\":\"$expires\",\"aclTags\":[\"tag:fleet-ops\"]}" \
                | jq -r .preAuthKey.key)
              ts up --login-server="$url" --authkey="$authkey" --hostname="$TS_HOSTNAME" \
                --shields-up --accept-dns=false --accept-routes=false
              echo "tailscale: logged in as tag:fleet-ops"
            fi
            ts ip -4
            wait "$tsd"
          EOT
          ]
          env {
            name  = "TS_SOCKET"
            value = local.tailscale_socket
          }
          env {
            name  = "TS_STATE_SECRET"
            value = local.tailscale_secret
          }
          env {
            name  = "TS_HOSTNAME"
            value = "ha-fleet-ops"
          }
          env {
            name  = "VAULT_ADDR"
            value = local.vault_addr
          }
          env {
            name  = "VAULT_ROLE"
            value = "ha-fleet-ops"
          }
          volume_mount {
            name       = "tailscale"
            mount_path = "/run/tailscale"
          }
          resources {
            requests = { cpu = "10m", memory = "48Mi" }
            limits   = { memory = "192Mi" }
          }
        }

        volume {
          name = "workspace"
          empty_dir {
            size_limit = "4Gi"
          }
        }
        volume {
          name = "tailscale"
          empty_dir {}
        }
        volume {
          name = "git-crypt-key"
          secret {
            secret_name  = kubernetes_secret.git_crypt_key.metadata[0].name
            default_mode = "0440"
          }
        }
        # Group-readable by fs_group 10001 and owned by root: ssh refuses a
        # key file only when the user owns it and others can read it.
        volume {
          name = "ssh-key"
          secret {
            secret_name  = "ha-fleet-worker"
            default_mode = "0440"
            items {
              key  = "ssh_private_key"
              path = "id_ed25519"
            }
          }
        }
        # Mounted as a directory (no subPath), so the kubelet refreshes the
        # file when ESO writes a rotated password.
        volume {
          name = "db-password"
          secret {
            secret_name  = "ha-fleet-db-creds"
            default_mode = "0440"
            items {
              key  = "DB_PASSWORD"
              path = "password"
            }
          }
        }
      }
    }
  }

  # The first apply can come before the worker image exists.
  wait_for_rollout = false

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      metadata[0].labels["tier"],                                                              # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }

  depends_on = [
    kubernetes_manifest.worker_secrets,
    kubernetes_manifest.worker_db_creds,
    kubernetes_role_binding.tailscale_state,
  ]
}
