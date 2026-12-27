variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }
variable "woodpecker_forgejo_url" { type = string }

# Read only by the forge-sync provisioner below. Every other consumer reads
# the woodpecker-secrets ExternalSecret, so no value reaches the state
# (ADR-0046).
ephemeral "vault_kv_secret_v2" "secrets" {
  mount = "secret"
  name  = "woodpecker"
}

locals {
  # Viktor alone. Until 2026-11-15 every namespace-owner was a Woodpecker admin
  # too, which reads every repo's secrets and runs any pipeline; a repo owner
  # needs no admin to run their own repo's pipelines.
  woodpecker_admins = "ViktorBarzin"

  # Pipeline step pods run on these nodes only (WOODPECKER_BACKEND_K8S_POD_NODE_SELECTOR
  # on all three agents). Each node that runs a step pulls and unpacks that
  # step's image (infra-ci, gha-runner, plugin-git, kubectl ...) onto its root
  # disk, and the workspace PVC is local-path on the same disk; spread over
  # five workers, every new image was unpacked five times. Three nodes, not
  # all five: with only node2 and node4, both sat at 98-99% memory requests
  # and every step pod waited Pending (infra#351, 2026-12-27) while node5 had
  # ~16Gi free. node1 is the GPU node and its memory requests sit above 90%.
  # A step pod waits Pending while all three are full.
  ci_nodes = ["k8s-node2", "k8s-node4", "k8s-node5"]
  # Built from the label resource, so the agents get the selector only once
  # both nodes carry the label.
  ci_node_selector = jsonencode(merge([for l in kubernetes_labels.ci_nodes : l.labels]...))
}

# Labels only this one key; the nodes' other labels are left alone. The field
# manager must be unique to this resource: kubernetes_labels is a server-side
# apply, and under the default manager ("Terraform") each apply drops every
# node label another stack set with that same default (proxy's gateway label).
resource "kubernetes_labels" "ci_nodes" {
  for_each      = toset(local.ci_nodes)
  api_version   = "v1"
  kind          = "Node"
  field_manager = "tf-woodpecker-ci-nodes"
  metadata {
    name = each.value
  }
  labels = {
    "woodpecker.viktorbarzin.me/ci-node" = "true"
  }
}

resource "kubernetes_namespace" "woodpecker" {
  metadata {
    name = "woodpecker"
    labels = {
      "resource-governance/custom-quota" = "true"
      tier                               = local.tiers.edge
      "restart-group"                    = "3-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_resource_quota" "woodpecker" {
  metadata {
    name      = "tier-quota"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  # Sized for every slot busy at once (2026-12-26): four chart-agent slots of
  # infra applies (3Gi request, 6Gi limit each), two gha-runner pipelines
  # (1.5Gi request, 12Gi limit each) and buildkitd (1Gi, 6Gi). At 16Gi/32Gi a
  # second fallback build next to busy applies would be refused by the quota.
  spec {
    hard = {
      "requests.cpu"    = "16"
      "requests.memory" = "24Gi"
      "limits.memory"   = "64Gi"
      pods              = "60"
    }
  }
}

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "woodpecker-secrets"
      namespace = "woodpecker"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "woodpecker-secrets"
        # The server and agents set reloader.stakater.com/search, so a value
        # changed in Vault restarts them once ESO syncs it. engineVersion and
        # mergePolicy are ESO's defaults, set here because the kubernetes
        # provider fails the update when ESO fills them in.
        template = {
          engineVersion = "v2"
          mergePolicy   = "Replace"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      dataFrom = [{
        extract = {
          key = "woodpecker"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.woodpecker]
}

# DB credentials from Vault database engine (rotated every 7 days — static
# role pg-woodpecker, rotation_period 604800 in stacks/vault). ExternalSecret
# provides WOODPECKER_DATABASE_DATASOURCE injected via
# server.extraSecretNamesForEnvFrom. envFrom does NOT hot-reload a running pod,
# so the target secret carries reloader.stakater.com/match="true" and the
# server sets reloader.stakater.com/search="true" (values.yaml); together they
# make Stakater Reloader restart the server when the rotated password lands —
# without it the pod kept using the revoked password until an unrelated restart
# (latent weekly rotation outage, fixed 2026-06-05).
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "woodpecker-db-creds"
      namespace = "woodpecker"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "woodpecker-db-creds"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            WOODPECKER_DATABASE_DATASOURCE = "postgres://woodpecker:{{ .password }}@${var.postgresql_host}:5432/woodpecker?sslmode=disable"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-woodpecker"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.woodpecker]
}

# The infra repo's git-crypt key, which the infra pipelines read through the
# API (ci-infra). A Secret since 2026-11-15: as a ConfigMap, every read-only
# role in the cluster could read it, power-user and namespace-owner included,
# and with it decrypt every git-crypt'd file in infra. ADR-0046 lists it as a
# Residual secret: its Vault copy is in secret/recovery, which ESO may not
# read, so the stack still builds it from the local key file.
variable "git_crypt_key_path" {
  type        = string
  description = "The infra git-crypt key file in the common git dir; set by terragrunt.hcl."
}

resource "kubernetes_secret" "git_crypt_key" {
  metadata {
    name      = "git-crypt-key"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  binary_data = {
    "key" = filebase64(var.git_crypt_key_path)
  }
}


# Database init job - REMOVED: database and user already exist.
# The job used -U root which doesn't work with CNPG (superuser is 'postgres').
# Vault DB engine manages the woodpecker credentials via rotation.

# Woodpecker server data is on local-path (node-local storage), NOT NFS.
# The old NFS PV was unused — PVC was already bound to local-path PV.
# No PV management needed here.

# Helm release for Woodpecker CI
# Database datasource is now injected from ExternalSecret via envFrom
resource "helm_release" "woodpecker" {
  name       = "woodpecker"
  namespace  = kubernetes_namespace.woodpecker.metadata[0].name
  repository = "oci://ghcr.io/woodpecker-ci/helm"
  chart      = "woodpecker"
  # 3.5.1 -> 3.7.5 (server/agent v3.19.0) on 2026-10-12. Apply this stack from
  # the main checkout, never from CI: the apply restarts the agent running the
  # pipeline, which kills it and leaves the release in pending-upgrade.
  version = "3.7.5"

  values = [
    templatefile("${path.module}/values.yaml", {
      forgejo_url       = var.woodpecker_forgejo_url
      woodpecker_admins = local.woodpecker_admins
      ci_node_selector  = local.ci_node_selector
    })
  ]

  # 1200, not 600: longer than the server's 15-minute startupProbe budget for
  # DB migrations (woodpecker_server_host_alias below), so a slow migration is
  # not cut short by an atomic rollback to the old image against an already
  # migrated database.
  timeout         = 1200
  atomic          = true
  cleanup_on_fail = true
  depends_on      = [kubernetes_manifest.db_external_secret, kubernetes_manifest.external_secret]
}

# Patch hostAliases onto the woodpecker-server StatefulSet — the chart (3.5.1,
# still true in 3.7.5) does NOT expose this field, so we have to do it after the helm release.
# Keeps the OAuth/forge-API path off the WAN gateway (forgejo.viktorbarzin.me
# resolves to the public IP via DNS, which round-trips through Cloudflare
# and routinely tripped 30s context-deadline timeouts when fetching pipeline
# config). We pin forgejo.viktorbarzin.me to the in-cluster Traefik Service
# ClusterIP (read dynamically below); Traefik serves the *.viktorbarzin.me
# wildcard so SNI verification still passes. ClusterIP (not the LB IP) avoids
# two traps: (1) the Traefik LB IP is ETP=Local and not reliably hairpin-
# reachable from an arbitrary pod's node; (2) a hard-coded LB IP rots on every
# Traefik renumber — this previously pinned 10.0.20.200, which went dead when
# Traefik moved to its dedicated .203 (2026-05-30), the same failure class the
# cloudflared origin hit (also fixed by targeting the in-cluster Service).
data "kubernetes_service" "traefik" {
  metadata {
    name      = "traefik"
    namespace = "traefik"
  }
}

# The same patch adds a startupProbe to the server container, which chart 3.7.5
# also does not expose. Migrations run before the HTTP listener starts, so a
# long one (the 3.18 log_entries migration walks ~4.5M rows here) needs more
# than liveness's 3 x 10s. The startupProbe allows 90 x 10s = 15 min, under the
# helm_release timeout of 1200s, and liveness only starts once it has passed.
# Fields the chart does not render survive Helm's three-way merge, as
# hostAliases has.
locals {
  woodpecker_server_patch = jsonencode({
    spec = {
      template = {
        spec = {
          hostAliases = [{
            ip        = data.kubernetes_service.traefik.spec[0].cluster_ip
            hostnames = ["forgejo.viktorbarzin.me"]
          }]
          containers = [{
            name = "server"
            startupProbe = {
              httpGet          = { path = "/healthz", port = 8000, scheme = "HTTP" }
              periodSeconds    = 10
              timeoutSeconds   = 10
              failureThreshold = 90
            }
          }]
        }
      }
    }
  })
}

resource "null_resource" "woodpecker_server_host_alias" {
  triggers = {
    # Re-run on helm version/values change, and when the patch itself changes
    # (including the Traefik ClusterIP, e.g. the Service is recreated) so the
    # alias and the startupProbe self-heal.
    helm_version = helm_release.woodpecker.version
    helm_values  = sha256(join("", helm_release.woodpecker.values))
    patch        = sha256(local.woodpecker_server_patch)
  }

  provisioner "local-exec" {
    command     = <<-BASH
      set -euo pipefail
      kubectl -n woodpecker patch statefulset/woodpecker-server --type=strategic --patch '${local.woodpecker_server_patch}'
      kubectl -n woodpecker rollout status statefulset/woodpecker-server --timeout=120s
    BASH
    interpreter = ["/bin/bash", "-c"]
  }

  depends_on = [helm_release.woodpecker]
}

# The Forgejo forge's OAuth client secret lives in Woodpecker's DATABASE, not
# in the env (infra#262). Woodpecker 3.x seeds only the primary forge (GitHub,
# forges.id 1) from WOODPECKER_* env; the Forgejo forge is forges.id 2, a
# DB-only row, so WOODPECKER_FORGEJO_SECRET in values.yaml never reaches it.
# On 2026-12-06 the secret was rotated in Forgejo and Vault and the server
# restarted with the new env, but row 2 kept the old secret: every token
# refresh for viktor then failed `invalid_client "invalid client secret"`,
# the 1 h access token expired, and every infra pipeline errored with
# "could not load config from forge ... token is expired".
#
# This pushes Vault's forgejo_client_id/secret into forge 2 through the admin
# API. The values are ephemeral reads, so the state holds neither them nor a
# hash of them (ADR-0046). After changing either one in Vault, increment
# forgejo_oauth_sync_version and apply; ESO and Reloader roll the server's
# env on their own. The server caches a forge client for 10 minutes
# (forgeCacheTTL, server/services/manager.go), so a change can take that long
# to take effect if the restarted server loaded the row before this ran.
locals {
  forgejo_oauth_sync_version = 1
}

ephemeral "vault_kv_secret_v2" "ci_global" {
  mount = "secret"
  name  = "ci/global"
}

resource "null_resource" "forgejo_forge_oauth_secret" {
  triggers = {
    sync_version = local.forgejo_oauth_sync_version
  }

  provisioner "local-exec" {
    command     = <<-BASH
      set -euo pipefail
      API=https://ci.viktorbarzin.me/api/forges/2
      CUR=$(curl -sSf -H "Authorization: Bearer $WP_TOKEN" "$API")
      [ "$(printf '%s' "$CUR" | jq -r .type)" = forgejo ] || { echo "forge 2 is not forgejo: $CUR" >&2; exit 1; }
      printf '%s' "$CUR" | jq -c --arg id "$CLIENT_ID" --arg s "$CLIENT_SECRET" \
        '. + {client: $id, oauth_client_secret: $s}' \
        | curl -sSf -o /dev/null -X PATCH -H "Authorization: Bearer $WP_TOKEN" \
            -H "Content-Type: application/json" --data-binary @- "$API"
      echo "Woodpecker forge 2 (forgejo) OAuth client synced from Vault"
    BASH
    interpreter = ["/bin/bash", "-c"]
    environment = {
      WP_TOKEN      = ephemeral.vault_kv_secret_v2.ci_global.data["woodpecker_api_token"]
      CLIENT_ID     = ephemeral.vault_kv_secret_v2.secrets.data["forgejo_client_id"]
      CLIENT_SECRET = ephemeral.vault_kv_secret_v2.secrets.data["forgejo_client_secret"]
    }
  }

  depends_on = [null_resource.woodpecker_server_host_alias]
}

# The agent and the step pods held cluster-admin through the woodpecker and
# woodpecker-default ClusterRoleBindings until 2026-11-15. The agent needs only
# the chart's Role in this namespace (pods, logs, PVCs, services, secrets), and
# step pods now run as their repo's account (repo-accounts.tf).

# --- Vault → Woodpecker Secret Sync ---
# Copies keys of Vault KV secret/ci/global into Woodpecker as REPO secrets,
# each into only the repos that use it, and keeps the Woodpecker crons
# (local.woodpecker_crons). Runs every 6 hours.
#
# Until 2026-11-15 every key went in as a GLOBAL secret, which any pipeline in
# any repo could read, and the keys included Viktor's Forgejo admin token and
# the sops age key. The pipelines then used three of the fourteen. A key not
# listed below stays in Vault and reaches no pipeline; the infra pipelines
# read Vault directly with their own token. The sync deletes the old global
# copies.
locals {
  # Vault key -> Woodpecker repo ids that may read it (from_secret uses in
  # every repo's .woodpecker, counted 2026-11-15).
  ci_repo_secrets = {
    "slack_webhook"     = ["1", "82"]            # ViktorBarzin/infra, viktor/infra
    "slack-webhook-url" = ["2", "6", "87", "88"] # Website, webhook-handler, audiobook-search, insta2spotify
    "dockerhub-token"   = ["77"]                 # viktor/claude-memory
    # CI routing (docs/architecture/ci-cd.md, "Routing builds through
    # Woodpecker"). github_ci_token is a copy of secret/viktor github_pat,
    # read only by infra's ci-route and gha-runner pipelines. Each migrated
    # repo gets woodpecker_api_token, to ask infra to route its pushes.
    "github_ci_token" = ["1"] # ViktorBarzin/infra
    # infra, and every repo moved by ci/route/migrate.py (Woodpecker ids;
    # names: GET /api/repos/<id>). 7 is immovika/realestate-crawler, whose
    # .woodpecker/build.yml routes its web/ builds.
    "woodpecker_api_token" = ["1", "2", "4", "6", "7", "9", "10", "78", "79", "87", "88", "121", "165", "167", "200", "201", "202", "203", "204", "205", "206", "207", "209", "210", "211", "212", "245", "278", "279", "312", "345", "378", "444", "445", "478", "511", "512", "545", "546", "547", "580", "581", "582", "583", "584", "585", "586", "587", "588", "589", "590", "591", "592", "614", "615", "616", "617", "618", "619", "620"]
  }
  # The trailing newline matters: the sync's `while read` drops a last line
  # without one, which kept the last pair (slack_webhook for repo 82) from
  # ever syncing until 2026-11-26.
  ci_repo_secret_lines = "${join("\n", flatten([
    for key, repos in local.ci_repo_secrets : [for r in repos : "${key} ${r}"]
  ]))}\n"

  # Woodpecker crons: the sync creates each one, or sets its schedule and
  # enabled flag when it exists. Before 2026-12-27 they were made by hand
  # through the API, and one made without "enabled" never fired. All live on
  # repo 1 (ViktorBarzin/infra): the admin token cannot start pipelines on
  # repo 82 (docs/architecture/ci-cd.md). A cron not listed here is left alone.
  woodpecker_crons = [
    # The Scheduled run (ADR-0064): every Pending stack, hourly.
    { repo = "1", name = "ci-scheduled", schedule = "0 * * * *", enabled = true },
    { repo = "1", name = "drift-detection", schedule = "0 4 * * *", enabled = true },
    { repo = "1", name = "renew-tls-certificate", schedule = "@weekly", enabled = true },
    { repo = "1", name = "renovate-rails-redispatch", schedule = "47 * * * *", enabled = true },
    { repo = "1", name = "router-provision", schedule = "17 * * * *", enabled = true },
    { repo = "1", name = "t3-membership-sync", schedule = "*/15 * * * *", enabled = false },
  ]
  woodpecker_cron_lines = "${join("\n", [for c in local.woodpecker_crons : "${c.repo}|${c.name}|${c.schedule}|${c.enabled}"])}\n"
}

resource "kubernetes_service_account" "vault_woodpecker_sync" {
  metadata {
    name      = "woodpecker-sync"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
}

resource "kubernetes_config_map" "vault_woodpecker_sync" {
  metadata {
    name      = "vault-woodpecker-sync"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }

  data = {
    "secrets.txt" = local.ci_repo_secret_lines
    "crons.txt"   = local.woodpecker_cron_lines
    "sync.sh"     = <<-SCRIPT
      #!/bin/sh
      set -e
      VAULT_ADDR="http://vault-active.vault.svc.cluster.local:8200"
      WP_API="http://woodpecker-server.woodpecker.svc.cluster.local/api"
      EVENTS='["cron","deployment","manual","push","tag"]'

      # Authenticate to Vault as the woodpecker-sync ServiceAccount
      SA_TOKEN=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)
      VAULT_TOKEN=$(curl -sf -X POST "$VAULT_ADDR/v1/auth/kubernetes/login" \
        -d "{\"role\":\"woodpecker-sync\",\"jwt\":\"$SA_TOKEN\"}" | jq -r .auth.client_token)
      if [ -z "$VAULT_TOKEN" ] || [ "$VAULT_TOKEN" = "null" ]; then
        echo "ERROR: Failed to authenticate to Vault"
        exit 1
      fi

      CIG=$(curl -sf -H "X-Vault-Token: $VAULT_TOKEN" "$VAULT_ADDR/v1/secret/data/ci/global")
      WP_TOKEN=$(echo "$CIG" | jq -r '.data.data.woodpecker_api_token // empty')
      if [ -z "$WP_TOKEN" ]; then
        echo "ERROR: No woodpecker_api_token in secret/ci/global"
        exit 1
      fi
      wp() { curl -sf -H "Authorization: Bearer $WP_TOKEN" -H "Content-Type: application/json" "$@"; }

      # Repo secrets: create, or update when present.
      synced=0
      while read -r NAME REPO; do
        [ -n "$NAME" ] || continue
        BODY=$(echo "$CIG" | jq -c --arg n "$NAME" --argjson e "$EVENTS" \
          '{name: $n, value: .data.data[$n], events: $e} | select(.value != null)')
        if [ -z "$BODY" ]; then echo "WARN: $NAME is not in secret/ci/global"; continue; fi
        wp -o /dev/null -X PATCH "$WP_API/repos/$REPO/secrets/$NAME" -d "$BODY" 2>/dev/null \
          || wp -o /dev/null -X POST "$WP_API/repos/$REPO/secrets" -d "$BODY"
        synced=$((synced + 1))
      done < /scripts/secrets.txt
      echo "Synced $synced repo secrets from Vault to Woodpecker"

      # Global secrets reach every repo, so none is kept.
      for NAME in $(wp "$WP_API/secrets" | jq -r '.[].name'); do
        wp -o /dev/null -X DELETE "$WP_API/secrets/$NAME" && echo "Deleted global secret $NAME"
      done

      # Crons: create, or set schedule, branch and enabled. A cron made
      # without "enabled": true never fires, so it is always sent.
      ncron=0
      while IFS='|' read -r REPO NAME SCHEDULE ENABLED; do
        [ -n "$NAME" ] || continue
        BODY=$(jq -nc --arg n "$NAME" --arg s "$SCHEDULE" --argjson e "$ENABLED" \
          '{name: $n, schedule: $s, branch: "master", enabled: $e}')
        ID=$(wp "$WP_API/repos/$REPO/cron" | jq -r --arg n "$NAME" '[.[] | select(.name == $n) | .id][0] // empty')
        if [ -n "$ID" ]; then
          wp -o /dev/null -X PATCH "$WP_API/repos/$REPO/cron/$ID" -d "$BODY"
        else
          wp -o /dev/null -X POST "$WP_API/repos/$REPO/cron" -d "$BODY"
          echo "Created cron $NAME on repo $REPO"
        fi
        ncron=$((ncron + 1))
      done < /scripts/crons.txt
      echo "Synced $ncron crons"
    SCRIPT
  }
}

resource "kubernetes_cron_job_v1" "vault_secret_sync" {
  metadata {
    name      = "vault-woodpecker-sync"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  spec {
    schedule                      = "0 */6 * * *"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    concurrency_policy            = "Forbid"
    job_template {
      metadata {}
      spec {
        template {
          metadata {}
          spec {
            service_account_name = kubernetes_service_account.vault_woodpecker_sync.metadata[0].name
            container {
              name    = "sync"
              image   = "alpine"
              command = ["/bin/sh", "-c", "apk add --no-cache curl jq && /bin/sh /scripts/sync.sh"]
              volume_mount {
                name       = "sync-script"
                mount_path = "/scripts"
              }
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "64Mi"
                }
              }
            }
            volume {
              name = "sync-script"
              config_map {
                name = kubernetes_config_map.vault_woodpecker_sync.metadata[0].name
              }
            }
            restart_policy = "OnFailure"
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

# Per-route ServersTransport: give woodpecker-server more than 30s to send its
# first response header (infra#109).
#
# WHY. Creating a manual/deployment pipeline (`POST /api/repos/1/pipelines`)
# makes woodpecker-server load the pipeline config from the forge synchronously
# BEFORE it answers the HTTP call. Repo 1 is ViktorBarzin/infra on the GitHub
# forge, so that fetch goes to api.github.com over the WAN — the one forge path
# the in-cluster `forgejo.viktorbarzin.me` hostAlias (see null_resource above)
# cannot shortcut. The config loader makes 4-6 sequential forge calls, each with
# a 30s per-call deadline (WOODPECKER_FORGE_TIMEOUT, values.yaml), so when GitHub
# is slow (not down) the cumulative wall-clock climbs past 30s. Traefik's global
# serversTransport responseHeaderTimeout is ALSO 30s (stacks/traefik .../main.tf),
# so it fired first and returned 504 — rendered by the error-pages middleware —
# even in cases woodpecker would have answered 200 a few seconds later. That was
# the 2026-10-03 symptom: two terminal-lobby release triggers 504'd at exactly
# Duration ~30012ms during a GitHub API brownout.
#
# This raises the header timeout for the woodpecker route alone to 180s (6 × the
# 30s forge-call deadline), so a slow-but-successful config load returns the real
# 200 instead of a masked 504. It does NOT help a full GitHub outage (repeated
# 503s fail fast); that needs a retry on the one-shot trigger curl in the
# terminal-lobby release workflow, which lives in another repo (see infra#109).
# Same pattern as stacks/terminal (330s long-poll) and stacks/reverse-proxy.
resource "kubernetes_manifest" "forge_slowfetch_transport" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "ServersTransport"
    metadata = {
      name      = "forge-slowfetch"
      namespace = kubernetes_namespace.woodpecker.metadata[0].name
    }
    spec = {
      forwardingTimeouts = {
        responseHeaderTimeout = "180s"
      }
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Forgejo webhooks + webhook_handler POSTs hit ci.viktorbarzin.me to trigger
  # pipelines; the Woodpecker API + OAuth flows also live here. Forward-auth
  # would block every machine-driven call. Woodpecker has its own OAuth login.
  # auth = "none": Forgejo webhooks + API calls trigger pipelines; Woodpecker OAuth handles login; forward-auth blocks webhook deliveries.
  auth            = "none"
  dns_type        = "non-proxied"
  namespace       = kubernetes_namespace.woodpecker.metadata[0].name
  name            = "ci"
  service_name    = "woodpecker-server"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Woodpecker CI"
    "gethomepage.dev/description"  = "CI/CD pipelines"
    "gethomepage.dev/icon"         = "woodpecker-ci.png"
    "gethomepage.dev/group"        = "Development & CI"
    "gethomepage.dev/pod-selector" = ""
    # infra#109: 180s header timeout for slow GitHub-forge config loads (see
    # kubernetes_manifest.forge_slowfetch_transport above). Ref format is
    # <namespace>-<name>@kubernetescrd.
    "traefik.ingress.kubernetes.io/service.serverstransport" = "woodpecker-forge-slowfetch@kubernetescrd"
  }
  depends_on = [kubernetes_manifest.forge_slowfetch_transport]
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# ── Rotation-window force-sync (infra#45) ────────────────────────────────────
# The woodpecker-rotation-sync CronJob that lived here was replaced on
# 2026-10-30 by the db-rotation-watcher in stacks/vault, which force-syncs
# woodpecker-db-creds (and every other database ExternalSecret) seconds after
# Vault rotates the role. Runbook: docs/runbooks/db-credential-rotation.md.

# ---------------------------------------------------------------------------
# Workspace-PVC reaper.
#
# WHY THIS EXISTS. Woodpecker's kubernetes backend creates one PVC per pipeline
# ("a temporary PVC is created for the lifetime of the pipeline") and deletes it
# in DestroyWorkflow. That cleanup is best-effort and leaks on two paths, both
# observed here:
#
#   1. DestroyWorkflow deletes every step pod BEFORE the volume, and returns on
#      the first pod error:
#
#          for _, stage := range conf.Stages {
#              for _, step := range stage.Steps {
#                  err := stopPod(ctx, e, step, ...)
#                  if err != nil { return err }   // <- never reaches stopVolume
#              }
#          }
#          ...
#          err = stopVolume(ctx, e, conf.Volume, ...)
#
#      stopPod suppresses only 404. Any apiserver timeout, conflict or 500
#      propagates and the PVC survives.
#
#   2. If the agent process dies while holding the task, DestroyWorkflow never
#      runs at all. The DB shows 23 workflows stuck `running` with finished=0
#      out of 7,556, plus 433 `killed` (Woodpecker cancels on the next push).
#      Workflow 6860 started 2026-08-16 00:38:27 and its PVC was created
#      00:38:28 — one second apart, still present 31 days later.
#
# NO WOODPECKER SETTING FIXES THIS. All 20 documented WOODPECKER_BACKEND_K8S_*
# vars were checked; none controls volume lifecycle, TTL, retention or reuse.
# The three touching storage are VOLUME_SIZE, STORAGE_CLASS and STORAGE_RWX.
#
# AND KUBERNETES GC CANNOT HELP. mkPersistentVolumeClaim sets only Name and
# Namespace in ObjectMeta — no ownerReferences and no labels — so there is no
# edge for the garbage collector to follow, and a reaper cannot use a label
# selector either. Hence the `wp-` name prefix below.
#
# WHAT IT ACTUALLY COSTS. Not much disk: measured with du on each node the seven
# orphans held ~130 MB total (node2 66M, node5 34M, node4 27M, node3 28K),
# because local-path enforces no quota and the 10G VOLUME_SIZE is a claim figure
# only. The real cost is that a leaked PVC on the WaitForFirstConsumer binding
# mode stays Pending forever with no consumer ever arriving, which fires
# PVCStuckPending permanently — two of them had been firing for 10 days.
resource "kubernetes_service_account" "pvc_reaper" {
  metadata {
    name      = "woodpecker-pvc-reaper"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
}

resource "kubernetes_role" "pvc_reaper" {
  metadata {
    name      = "woodpecker-pvc-reaper"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  # Namespaced deliberately. The sibling pod reaper in infra-maintenance uses a
  # ClusterRole because it sweeps -A; this one must never reach outside
  # woodpecker. No PV verbs are needed: local-path is reclaimPolicy=Delete, so
  # deleting the PVC cascades to the PV and the provisioner's teardown pod
  # removes /opt/local-path-provisioner/<pv>_woodpecker_<pvc>.
  rule {
    api_groups = [""]
    resources  = ["persistentvolumeclaims"]
    verbs      = ["list", "delete"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list"]
  }
}

resource "kubernetes_role_binding" "pvc_reaper" {
  metadata {
    name      = "woodpecker-pvc-reaper"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.pvc_reaper.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.pvc_reaper.metadata[0].name
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
}

resource "kubernetes_cron_job_v1" "pvc_reaper" {
  metadata {
    name      = "woodpecker-pvc-reaper"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  spec {
    # Hourly since 2026-12-26 (was daily at 04:37). A leak costs ~20 MB, but
    # every leaked claim also fires PVCStuckPending, and with a daily run and
    # the old 24h age gate a claim leaked in the evening fired for ~34 hours
    # (wp-01masv3s4dh81r5ecpnrwbsbxg, leaked 2026-12-26 18:52 UTC when an
    # apiserver EOF made "could not destroy workflow" skip stopVolume).
    # Offset minute is the house convention so reapers do not all land on the
    # same tick.
    schedule                      = "37 * * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 1
    concurrency_policy            = "Forbid"
    job_template {
      metadata {
        name = "woodpecker-pvc-reaper"
      }
      spec {
        ttl_seconds_after_finished = 600
        # Same reasoning as cleanup-failed-pods (infra-maintenance, commit
        # 22ba5c67): with concurrency_policy Forbid, a run that never finishes
        # silently cancels every later schedule, so the deadline is what keeps
        # the cadence. That job wedged for real when the apiserver restarted
        # mid-run.
        active_deadline_seconds = 300
        template {
          metadata {
            name = "woodpecker-pvc-reaper"
          }
          spec {
            service_account_name = kubernetes_service_account.pvc_reaper.metadata[0].name
            container {
              name  = "reap"
              image = "bitnami/kubectl:latest"
              command = ["/bin/sh", "-c", <<-EOT
                set -u

                # Every PVC referenced by any pod in the namespace, in ANY phase.
                # Phase matters: a pipeline mid-run has a Running pod holding its
                # claim, and a pod that is Pending because its node is busy still
                # owns one. Filtering by phase here would delete a live workspace.
                kubectl -n woodpecker get pods \
                  -o go-template='{{range .items}}{{range .spec.volumes}}{{if .persistentVolumeClaim}}{{.persistentVolumeClaim.claimName}}{{"\n"}}{{end}}{{end}}{{end}}' \
                  | sort -u > /tmp/inuse

                now=$(date +%s)

                # Only wp-* claims. Woodpecker names them wp-<workflow-ulid>-N-<volume>,
                # and nothing else in this namespace uses that prefix. There are no
                # labels to select on, which is the upstream gap this works around.
                kubectl -n woodpecker get pvc \
                  -o go-template='{{range .items}}{{.metadata.name}} {{.metadata.creationTimestamp}}{{"\n"}}{{end}}' \
                  | while read -r name created; do
                      case "$name" in wp-*) ;; *) continue ;; esac
                      [ -n "$created" ] || continue

                      # Never touch a claim a pod still references.
                      if grep -qxF "$name" /tmp/inuse; then continue; fi

                      # Age gate. A pipeline can outlive its own pods briefly
                      # between steps, so a claim is only orphaned if it has been
                      # unreferenced AND is older than any plausible workflow.
                      # Measured in the Woodpecker DB over the 30 days to
                      # 2026-12-26 (7,137 finished workflows): p99.9 55 min, max
                      # 1h55m (a killed one; the 1h pipeline timeout ends the
                      # rest). 6h is three times that max, because deleting a
                      # live workspace fails a build. Was 24h until 2026-12-26.
                      age_start=$(date -d "$created" +%s 2>/dev/null) || continue
                      [ $((now - age_start)) -gt 21600 ] || continue

                      echo "reaping orphaned workspace PVC $name (created $created)"
                      kubectl -n woodpecker delete pvc "$name" --ignore-not-found
                    done
              EOT
              ]
            }
            restart_policy = "Never"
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
