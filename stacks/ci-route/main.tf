# ci-route: starts each listed repo's GitHub workflows when Forgejo reports a
# push (docs/architecture/ci-cd.md, "ci-route"; plan
# docs/plans/2026-12-27-iops-ci-programme.md, unit 4). It replaces the two
# relay pipelines every app push used to start in Woodpecker: the app's
# .woodpecker/build.yml, then infra's ci-route pipeline. One instance-wide
# Forgejo webhook posts every push to the Service; the code is ci/route
# (service.py, rules.py, ci_route.py) and the image is built by
# .github/workflows/build-ci-route.yml, which rolls it out through
# first-party-deploy.
#
# Which repos build: repos.txt (opt-in). What a push builds: build.yml on the
# default branch, or the repo's own .ci-route.yml.

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

variable "forgejo_api_host" {
  type    = string
  default = "https://forgejo.viktorbarzin.me"
}

locals {
  namespace = "ci-route"
  labels    = { app = "ci-route" }
  # Dry run: the service decides and logs every route but dispatches nothing,
  # while the relay pipelines still build. Off at cut-over, once the GitHub
  # tokens in secret/ci-route exist (docs/runbooks/ci-route.md).
  dry_run = true
  # Woodpecker repo id of the gha-runner pipeline, which the service starts
  # when a build goes to the homelab runner. Empty while dry_run is on.
  runner_woodpecker_repo = ""
}

resource "kubernetes_namespace" "ci_route" {
  metadata {
    name = local.namespace
    labels = {
      tier = local.tiers.aux
      # A push while the service is down is not lost: the backstop pass at
      # start builds every tip GitHub has no run for.
      "restart-group" = "3-nice-to-have"
    }
  }
}

# secret/ci-route: webhook_secret and api_token (random), forgejo_token (a
# read:repository token of viktor, minted with the Forgejo CLI, for push
# mirrors, compare and the rules file), woodpecker_token (the gha-runner
# repo's bot) and github_token_<owner> (fine-grained, one per GitHub owner).
# GITHUB_TOKEN_FALLBACK is today's all-scope github_ci_token; the service
# uses it only while DRY_RUN is set, to read what it needs for a dry run.
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ci-route"
      namespace = kubernetes_namespace.ci_route.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target          = { name = "ci-route" }
      data = [
        { secretKey = "WEBHOOK_SECRET", remoteRef = { key = "ci-route", property = "webhook_secret" } },
        { secretKey = "API_TOKEN", remoteRef = { key = "ci-route", property = "api_token" } },
        { secretKey = "FORGEJO_TOKEN", remoteRef = { key = "ci-route", property = "forgejo_token" } },
        { secretKey = "WOODPECKER_TOKEN", remoteRef = { key = "ci-route", property = "woodpecker_token" } },
        { secretKey = "GITHUB_TOKEN_VIKTORBARZIN", remoteRef = { key = "ci-route", property = "github_token_viktorbarzin" } },
        { secretKey = "GITHUB_TOKEN_IMMOVIKA", remoteRef = { key = "ci-route", property = "github_token_immovika" } },
        { secretKey = "GITHUB_TOKEN_FALLBACK", remoteRef = { key = "ci/global", property = "github_ci_token" } },
        { secretKey = "SLACK_WEBHOOK", remoteRef = { key = "ci/global", property = "slack_webhook" } },
      ]
    }
  }
}

resource "kubernetes_config_map" "repos" {
  metadata {
    name      = "ci-route-repos"
    namespace = kubernetes_namespace.ci_route.metadata[0].name
  }
  # The service re-reads the file when the mounted ConfigMap changes, so a
  # new repo needs no restart.
  data = {
    "repos.txt" = file("${path.module}/repos.txt")
  }
}

resource "kubernetes_deployment" "ci_route" {
  metadata {
    name      = "ci-route"
    namespace = kubernetes_namespace.ci_route.metadata[0].name
    # Kyverno copies the namespace tier onto every Deployment; set it here too.
    labels = merge(local.labels, { tier = local.tiers.aux })
  }
  spec {
    replicas = 1
    selector {
      match_labels = local.labels
    }
    template {
      metadata {
        labels = local.labels
        annotations = {
          "secret.reloader.stakater.com/reload" = "ci-route"
        }
      }
      spec {
        image_pull_secrets {
          # PRIVATE ghcr package (infra's default); cloned in by Kyverno
          # (stacks/kyverno/modules/kyverno/ghcr-credentials.tf).
          name = "ghcr-credentials"
        }
        security_context {
          run_as_non_root = true
          run_as_user     = 65534
        }
        container {
          name = "ci-route"
          # CI_SETS_IMAGE: first-party-deploy moves the tag after each build.
          image = "ghcr.io/viktorbarzin/ci-route:f9dfded45329bb63d3b0cff2675bb5466929d74a"
          env_from {
            secret_ref {
              name = "ci-route"
            }
          }
          env {
            name  = "DRY_RUN"
            value = local.dry_run ? "1" : "0"
          }
          env {
            name  = "RUNNER_WOODPECKER_REPO"
            value = local.runner_woodpecker_repo
          }
          env {
            name  = "OPT_IN_FILE"
            value = "/config/repos.txt"
          }
          port {
            container_port = 8080
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds = 10
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds    = 30
            failure_threshold = 4
          }
          resources {
            requests = { cpu = "10m", memory = "48Mi" }
            limits   = { memory = "128Mi" }
          }
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
          }
          volume_mount {
            name       = "repos"
            mount_path = "/config"
            read_only  = true
          }
        }
        volume {
          name = "repos"
          config_map {
            name = kubernetes_config_map.repos.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # CI_SETS_IMAGE
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_manifest.external_secret]
}

resource "kubernetes_service" "ci_route" {
  metadata {
    name      = "ci-route"
    namespace = kubernetes_namespace.ci_route.metadata[0].name
    labels    = local.labels
    annotations = {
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
  }
}

# For the homelab CLI on the devvm: GET /routes (what happened to a commit)
# and POST /route. LAN and VPN only.
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": the callers are the homelab CLI and pipelines, not
  # browsers. POST /route needs the service's API token and the webhook its
  # HMAC signature; GET /routes and /metrics show commit routes only, and
  # allow_local_access_only keeps them on the LAN and VPN.
  auth                    = "none"
  namespace               = kubernetes_namespace.ci_route.metadata[0].name
  name                    = "ci-route"
  service_name            = kubernetes_service.ci_route.metadata[0].name
  port                    = 8080
  root_domain             = "viktorbarzin.me"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  dns_type                = "internal"
  external_monitor        = false
  anti_ai_scraping        = false
  skip_default_rate_limit = true
  homepage_enabled        = false
}

# --- The Forgejo system webhook ---
# One instance-wide hook: Forgejo posts every push in every repo to the
# Service, which drops repos that are not in repos.txt. The secret signs each
# body (X-Forgejo-Signature, HMAC-SHA256).

ephemeral "vault_kv_secret_v2" "ci_global" {
  mount = "secret"
  name  = "ci/global"
}

# The hook's secret is a Residual secret (docs/agents/residual-secrets.md):
# restapi_object keeps its whole body in the state. kv_field reads only this
# field, so no other key of secret/ci-route reaches the state.
module "webhook_secret" {
  source = "../../modules/vault/kv_field"
  path   = "ci-route"
  field  = "webhook_secret"
}

provider "restapi" {
  uri                  = "${var.forgejo_api_host}/api/v1"
  bearer_token         = ephemeral.vault_kv_secret_v2.ci_global.data["forgejo_repo_token"]
  write_returns_object = true
  id_attribute         = "id"
  update_method        = "PATCH"
  timeout              = 30
}

resource "restapi_object" "forgejo_push_hook" {
  path = "/admin/hooks"
  data = jsonencode({
    type   = "forgejo"
    active = true
    events = ["push"]
    config = {
      url          = "http://ci-route.ci-route.svc.cluster.local:8080/hooks/forgejo"
      content_type = "json"
      secret       = sensitive(module.webhook_secret.value)
      # Without it POST /admin/hooks makes a default webhook, which Forgejo
      # only copies into repos created later (routers/api/v1/utils/hook.go).
      is_system_webhook = "true"
    }
  })
  # Forgejo never returns the secret or the flag, and adds fields of its own
  # (id, created_at, branch_filter...).
  ignore_changes_to       = ["config.secret", "config.is_system_webhook"]
  ignore_server_additions = true
  # Deliveries start the moment the hook exists; let the service be up first.
  depends_on = [kubernetes_deployment.ci_route]
}
