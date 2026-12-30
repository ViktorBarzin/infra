# =============================================================================
# goldmane-edge-aggregator — durable who-talks-to-whom audit trail (ADR-0014 / #58)
# =============================================================================
# A small Go service that streams Calico Goldmane's gRPC Flows API (mTLS) and
# upserts the unique service-to-service edge set into Postgres, plus a daily
# Slack digest CronJob of first-seen edges. Code lives in the standalone
# `goldmane-edge-aggregator` repo; the authoritative deploy spec is its
# DEPLOY.md. This stack is the infra side of that spec.
#
# Goldmane runs as `Service goldmane:7443` (gRPC/mTLS) in calico-system, enabled
# via the operator CR in stacks/calico/main.tf. The durable Loki path is NOT
# the operator CRs — this service IS the durable trail.
#
# Structure mirrors stacks/claude-memory (the canonical Tier-1 pattern): a
# per-service namespace, a CNPG Postgres DB + role + Vault 7-day rotation +
# ExternalSecret -> DATABASE_URL, the Reloader annotation, and the
# Terragrunt-generated backend.tf/providers.tf/tiers.tf layout. The novel bit is
# minting an mTLS client cert from the Tigera CA (hashicorp/tls; see versions.tf).
#
# IMAGE: ghcr.io/viktorbarzin/goldmane-edge-aggregator is PRIVATE. Onboarding
# MUST add the "goldmane-edge-aggregator" namespace to the ghcr-credentials
# Kyverno allowlist (stacks/kyverno/modules/kyverno/ghcr-credentials.tf,
# local.ghcr_private_namespaces) so the Kyverno-synced `ghcr-credentials` secret
# is cloned into this namespace — otherwise the pulls 401. The imagePullSecrets
# reference below assumes that entry exists.
# =============================================================================

variable "postgresql_host" { type = string }
variable "tls_secret_name" {
  type      = string
  sensitive = true
}

# -----------------------------------------------------------------------------
# 1. Namespace
# -----------------------------------------------------------------------------
locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "goldmane_edge_aggregator" {
  metadata {
    name = "goldmane-edge-aggregator"
    labels = merge({
      name = "goldmane-edge-aggregator"
      # Tier 4-aux: a small off-path consumer service, like claude-memory.
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# -----------------------------------------------------------------------------
# 2. Goldmane mTLS client certificate (minted from the Tigera CA)
# -----------------------------------------------------------------------------
# The aggregator dials goldmane:7443 over mutual TLS. We mint a client cert
# signed by the Tigera CA (the same CA that issues Goldmane's serving cert), so
# Goldmane requires mutual TLS on :7443 and verifies the client cert chains to
# the Tigera CA — it does NOT authorize by client identity, so ANY Tigera-CA-
# signed cert is accepted. Rather than copy the Tigera CA PRIVATE KEY into TF
# state to mint our own (a needless CA-key exposure; the hashicorp/tls provider
# is also incompatible with this repo's global generate-providers/lockfile
# pattern), we REUSE the operator-minted, Tigera-CA-signed client cert
# `whisker-backend-key-pair` (calico-system). We never touch the CA key.
# ESO copies it through a namespace SecretStore on the Kubernetes provider
# (ADR-0046), so no Terraform state holds the key, and an operator rotation
# reaches this namespace within the refresh interval with no apply.
# (Hardening follow-up: mint an own-identity cert in-namespace if Whisker is
# ever removed.)
resource "kubernetes_service_account_v1" "whisker_reader" {
  metadata {
    name      = "whisker-key-pair-reader"
    namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
  }
}

# Read access to the one Secret only. The provider validates the store with a
# SelfSubjectRulesReview, which every authenticated identity may create.
resource "kubernetes_role_v1" "whisker_reader" {
  metadata {
    name      = "goldmane-whisker-key-pair-reader"
    namespace = "calico-system"
  }
  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    resource_names = ["whisker-backend-key-pair"]
    verbs          = ["get"]
  }
}

resource "kubernetes_role_binding_v1" "whisker_reader" {
  metadata {
    name      = "goldmane-whisker-key-pair-reader"
    namespace = "calico-system"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.whisker_reader.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.whisker_reader.metadata[0].name
    namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
  }
}

resource "kubernetes_manifest" "calico_secret_store" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "SecretStore"
    metadata = {
      name      = "calico-system"
      namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
    }
    spec = {
      provider = {
        kubernetes = {
          remoteNamespace = "calico-system"
          server = {
            caProvider = { type = "ConfigMap", name = "kube-root-ca.crt", key = "ca.crt" }
          }
          auth = {
            serviceAccount = { name = kubernetes_service_account_v1.whisker_reader.metadata[0].name }
          }
        }
      }
    }
  }
  depends_on = [kubernetes_role_binding_v1.whisker_reader]
}

# The CA bundle that verifies Goldmane's serving cert. It lives ONLY in
# calico-system (ConfigMap `tigera-ca-bundle`; since calico 3.33 it holds
# `ca-bundle.crt`, `ca.crt` and `tigera-ca-bundle.crt`). We read
# it and recreate it as a ConfigMap in this namespace so the pod can mount it
# (a ConfigMap cannot be cross-namespace-mounted).
data "kubernetes_config_map" "tigera_ca_bundle" {
  metadata {
    name      = "tigera-ca-bundle"
    namespace = "calico-system"
  }
}

resource "kubernetes_config_map" "tigera_ca_bundle" {
  metadata {
    name      = "tigera-ca-bundle"
    namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
  }
  # Copy only the `tigera-ca-bundle.crt` key, mounted at
  # /etc/tigera-ca/tigera-ca-bundle.crt so the service's default
  # CA_CERT_PATH (/etc/tigera-ca/tigera-ca-bundle.crt) resolves with no override.
  # Copying the whole map drifted whenever the operator added a key (calico
  # 3.33 added `ca.crt`); a change to this key's content still shows as drift.
  data = {
    "tigera-ca-bundle.crt" = data.kubernetes_config_map.tigera_ca_bundle.data["tigera-ca-bundle.crt"]
  }
}

# Client cert + key for mTLS to goldmane:7443, mounted at TLS_CERT_PATH /
# TLS_KEY_PATH defaults (/etc/goldmane-client-tls/tls.crt and .../tls.key).
# Copied verbatim from the operator's whisker-backend client key-pair, which
# is already Tigera-CA-signed, which is all Goldmane verifies. The source
# Secret is Opaque, so this one is too.
resource "kubernetes_manifest" "goldmane_client_tls" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.goldmane_client_tls_name
      namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = kubernetes_manifest.calico_secret_store.manifest.metadata.name
        kind = "SecretStore"
      }
      target = {
        name           = local.goldmane_client_tls_name
        creationPolicy = "Owner"
        template       = { type = "Opaque" }
      }
      data = [
        for k in ["tls.crt", "tls.key"] : {
          secretKey = k
          remoteRef = { key = "whisker-backend-key-pair", property = k }
        }
      ]
    }
  }
}

locals {
  goldmane_client_tls_name = "goldmane-client-tls"
}

# Moved to the ExternalSecret above on 2026-12-07 (ADR-0046). ESO adopted the
# Secret with the same data, so nothing restarted.
removed {
  from = kubernetes_secret.goldmane_client_tls
  lifecycle {
    destroy = false
  }
}

# -----------------------------------------------------------------------------
# 3. Postgres: DB + role `goldmane_edges`, Vault 7-day rotation, DATABASE_URL
# -----------------------------------------------------------------------------
# Idempotent create of the role + DB using the CNPG root creds from Vault
# (dbaas_root_password, through an ExternalSecret), much mirroring claude-memory's db_init Job. The
# service creates the `edge` table itself at startup (migrations/0001_edge.sql),
# so no migration Job is needed.
# Root and initial role passwords for the Job below, from Vault
# secret/goldmane-edge-aggregator.
resource "kubernetes_manifest" "db_init_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "goldmane-edges-db-init"
      namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "goldmane-edges-db-init"
      }
      data = [
        { secretKey = "ROOT_PASSWORD", remoteRef = { key = "goldmane-edge-aggregator", property = "dbaas_root_password" } },
        { secretKey = "DB_PASSWORD", remoteRef = { key = "goldmane-edge-aggregator", property = "db_password" } },
      ]
    }
  }
}

resource "kubernetes_job" "db_init" {
  metadata {
    name      = "goldmane-edges-db-init"
    namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
  }
  spec {
    template {
      metadata {}
      spec {
        container {
          name  = "db-init"
          image = "postgres:19.0-alpine"
          command = [
            "sh", "-c",
            <<-EOT
              set -e
              # -d postgres: psql defaults the database name to the username;
              # the root user has no root-named database, so be explicit.
              # PGPASSWORD and DB_PASSWORD come from the goldmane-edges-db-init
              # Secret, so the Job spec and the state hold no password.
              psql -h ${var.postgresql_host} -U root -d postgres -tc "SELECT 1 FROM pg_roles WHERE rolname='goldmane_edges'" | grep -q 1 || \
                psql -h ${var.postgresql_host} -U root -d postgres -c "CREATE ROLE goldmane_edges WITH LOGIN PASSWORD '$DB_PASSWORD'"
              psql -h ${var.postgresql_host} -U root -d postgres -tc "SELECT 1 FROM pg_database WHERE datname='goldmane_edges'" | grep -q 1 || \
                psql -h ${var.postgresql_host} -U root -d postgres -c "CREATE DATABASE goldmane_edges OWNER goldmane_edges"
              psql -h ${var.postgresql_host} -U root -d postgres -c "GRANT ALL PRIVILEGES ON DATABASE goldmane_edges TO goldmane_edges"
              echo "Database init complete"
            EOT
          ]
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.db_init_secret.manifest.spec.target.name
                key  = "ROOT_PASSWORD"
              }
            }
          }
          env {
            name = "DB_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.db_init_secret.manifest.spec.target.name
                key  = "DB_PASSWORD"
              }
            }
          }
        }
        restart_policy = "Never"
      }
    }
    backoff_limit = 3
  }
  wait_for_completion = true
  timeouts {
    create = "2m"
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno injects dns_config (ndots=2); ignore it so
    # this idempotent Job isn't replaced (Jobs are immutable) on every apply.
    ignore_changes = [spec[0].template[0].spec[0].dns_config]
  }
}

# ExternalSecret projecting the Vault-rotated (7-day) credential into a K8s
# Secret as DATABASE_URL. The Vault DB static role `pg-goldmane-edges` and its
# place in the CNPG connection allowlist are added in stacks/vault/main.tf
# (see this stack's terragrunt.hcl note). remoteRef key: static-creds/pg-goldmane-edges.
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "goldmane-edges-db-creds"
      namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "goldmane-edges-db-creds"
        template = {
          data = {
            DATABASE_URL = "postgresql://goldmane_edges:{{ .password }}@${var.postgresql_host}:5432/goldmane_edges"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-goldmane-edges"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.goldmane_edge_aggregator]
}

# -----------------------------------------------------------------------------
# 4. Slack webhook (reuse the alert-digest incoming webhook)
# -----------------------------------------------------------------------------
# The monitoring alert-digest CronJob posts with the Slack incoming webhook at
# Vault secret/monitoring -> key `alertmanager_slack_api_url`
# (stacks/monitoring/modules/monitoring/alert_digest.tf). Project that same URL
# into this namespace as SLACK_WEBHOOK_URL via an ExternalSecret (no new
# webhook). The digest CronJob defaults to #security.
resource "kubernetes_manifest" "slack_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "goldmane-edges-slack"
      namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "goldmane-edges-slack"
      }
      data = [{
        secretKey = "SLACK_WEBHOOK_URL"
        remoteRef = {
          key      = "viktor"
          property = "alertmanager_slack_api_url"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.goldmane_edge_aggregator]
}

# -----------------------------------------------------------------------------
# 4b. Service graph ingest token (ADR-0065, specs/009-service-graph)
# -----------------------------------------------------------------------------
# CI sends Declared and Live Edges to PUT /v1/config-edges with this bearer
# token; it reads the same value from Vault secret/goldmane-edge-aggregator,
# property ingest_token. The value never enters Terraform state.
resource "kubernetes_manifest" "ingest_token_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "goldmane-edges-ingest-token"
      namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "goldmane-edges-ingest-token"
      }
      data = [{
        secretKey = "INGEST_TOKEN"
        remoteRef = {
          key      = "goldmane-edge-aggregator"
          property = "ingest_token"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.goldmane_edge_aggregator]
}

# -----------------------------------------------------------------------------
# 5. aggregate — Deployment (long-running gRPC stream -> Postgres upserts)
# -----------------------------------------------------------------------------
resource "kubernetes_deployment" "aggregate" {
  depends_on = [
    kubernetes_job.db_init,
    kubernetes_manifest.db_external_secret,
    kubernetes_manifest.ingest_token_external_secret,
  ]
  metadata {
    name      = "goldmane-edge-aggregator"
    namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
    labels = {
      app  = "goldmane-edge-aggregator"
      tier = local.tiers.aux
    }
    annotations = {
      # Credential is env-injected and read only at startup; the 7-day rotation
      # must bounce the pod or it keeps the stale password and silently fails
      # DB auth (infra CLAUDE.md Reloader rule). The client cert is loaded at
      # start too, so a Whisker cert rotation (ESO copies it) also bounces it,
      # and so does a new ingest token.
      "secret.reloader.stakater.com/reload" = "goldmane-edges-db-creds,goldmane-client-tls,goldmane-edges-ingest-token"
    }
  }
  spec {
    # 1 replica: the edge set is a global upsert keyed on the edge identity
    # (source/destination workload, namespace and endpoint type, destination
    # service and port, action); a second replica only doubles writes for no
    # benefit (Goldmane streams per-flow). Stateless (no PVC) so RollingUpdate
    # is fine.
    replicas = 1
    selector {
      match_labels = {
        app = "goldmane-edge-aggregator"
      }
    }
    template {
      metadata {
        labels = {
          app = "goldmane-edge-aggregator"
        }
      }
      spec {
        priority_class_name = local.rg.class
        # PRIVATE ghcr image — cloned into this namespace by the Kyverno
        # sync-ghcr-credentials allowlist policy (add this ns to that list).
        image_pull_secrets {
          name = "ghcr-credentials"
        }
        container {
          name = "aggregate"
          # CI (GHA -> ghcr) overwrites this to :<sha8> via `kubectl set image`;
          # the image tag is in ignore_changes below so the SHA sticks across
          # `terragrunt apply` (fleet image-pin convention). Placeholder :latest
          # until the deploy pipeline runs.
          image = "ghcr.io/viktorbarzin/goldmane-edge-aggregator:latest"
          args  = ["aggregate"]

          # Goldmane mTLS. GOLDMANE_HOST default host sans port =>
          # ServerName "goldmane.calico-system.svc.cluster.local", which is a SAN
          # on the live Goldmane serving cert (verified 2026-06-24:
          # DNS:goldmane{,.calico-system{,.svc{,.cluster.local}}}). So no
          # GOLDMANE_SERVER_NAME override and no GOLDMANE_TLS_INSECURE needed.
          env {
            name  = "GOLDMANE_HOST"
            value = "goldmane.calico-system.svc.cluster.local:7443"
          }
          # TLS_CERT_PATH / TLS_KEY_PATH / CA_CERT_PATH are left at their image
          # defaults (/etc/goldmane-client-tls/tls.{crt,key} and
          # /etc/tigera-ca/tigera-ca-bundle.crt) — the mounts below match them.

          env {
            name = "DATABASE_URL"
            value_from {
              secret_key_ref {
                name = "goldmane-edges-db-creds"
                key  = "DATABASE_URL"
              }
            }
          }

          # Service graph HTTP server (ADR-0065): GET /v1/graph for the
          # devvm hook, the CLI and alert-fixer; PUT /v1/config-edges for CI;
          # GET /healthz for the readiness probe.
          port {
            name           = "http"
            container_port = 8080
          }
          env {
            name  = "HTTP_ADDR"
            value = ":8080"
          }
          # spec 009 edge.observed-ignore: these namespaces route to, scrape or
          # probe nearly every Service (traefik 399 namespaces, monitoring 84,
          # uptime-kuma 73 on 2026-12-27), so their traffic is not dependency.
          # verify runs post-deploy checks against each stack.
          env {
            name  = "OBSERVED_IGNORE_SOURCES"
            value = "traefik,monitoring,uptime-kuma,verify"
          }
          env {
            name = "INGEST_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.ingest_token_external_secret.manifest.spec.target.name
                key  = "INGEST_TOKEN"
                # Optional: until ingest_token is in Vault the Secret does not
                # exist, and the pod must still start and serve the flow
                # trail. An empty token refuses every ingest with 401.
                optional = true
              }
            }
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 3
            period_seconds        = 10
          }

          volume_mount {
            name       = "goldmane-client-tls"
            mount_path = "/etc/goldmane-client-tls"
            read_only  = true
          }
          volume_mount {
            name       = "tigera-ca"
            mount_path = "/etc/tigera-ca"
            read_only  = true
          }

          resources {
            # Idles low: a single gRPC stream + periodic upserts. requests=limits
            # per the repo memory rule; no CPU limit (CFS throttling). Right-size
            # later with krr.
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }

        volume {
          name = "goldmane-client-tls"
          secret {
            secret_name = kubernetes_manifest.goldmane_client_tls.manifest.spec.target.name
          }
        }
        volume {
          name = "tigera-ca"
          config_map {
            name = kubernetes_config_map.tigera_ca_bundle.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      # Stakater Reloader stamps this on every secret-triggered restart. The
      # 2026-08-14 switch to reloadStrategy = annotations (stacks/reloader) moved
      # the marker onto this pod-template annotation on the expectation that
      # Terraform does not manage it, but it does wherever the pod template
      # declares annotations, so it planned as a removal on every run.
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      # Deploy path (bead code-smm1, 2026-09-19): GHA posts to Woodpecker repo
      # 378 with the immutable :<sha8>, and .woodpecker/deploy.yml runs
      # kubectl set image.
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

# -----------------------------------------------------------------------------
# 5b. Service graph endpoint: Service and internal ingress (ADR-0065)
# -----------------------------------------------------------------------------
# In-cluster readers (alert-fixer, CI ingest) use the Service; the devvm hook
# and `homelab edges --dependents` use service-graph.viktorbarzin.me.
resource "kubernetes_service" "aggregate" {
  metadata {
    name      = "goldmane-edge-aggregator"
    namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
    labels = {
      app = "goldmane-edge-aggregator"
    }
  }
  spec {
    selector = {
      app = "goldmane-edge-aggregator"
    }
    port {
      name        = "http"
      port        = 8080
      target_port = 8080
    }
  }
}

module "service_graph_ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Internal-only: the A record holds the internal LB IP and shadows the *
  # wildcard, and home-lans-only drops any other source at Traefik.
  # auth = "none": read-only service topology on the internal LB, read by the devvm hook and CLI with no browser; PUT needs the ingest token.
  auth              = "none"
  dns_type          = "internal"
  extra_middlewares = ["traefik-home-lans-only@kubernetescrd"]
  external_monitor  = false
  anti_ai_scraping  = false # a JSON API for agents
  homepage_enabled  = false
  namespace         = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
  name              = "service-graph"
  service_name      = kubernetes_service.aggregate.metadata[0].name
  port              = 8080
  tls_secret_name   = var.tls_secret_name
  # No Turnstile gate: machine-only JSON API.
  turnstile = false
}

# -----------------------------------------------------------------------------
# 6. digest — daily CronJob (first-seen edges -> Slack)
# -----------------------------------------------------------------------------
resource "kubernetes_cron_job_v1" "digest" {
  depends_on = [
    kubernetes_job.db_init,
    kubernetes_manifest.db_external_secret,
    kubernetes_manifest.slack_external_secret,
  ]
  metadata {
    name      = "goldmane-edges-digest"
    namespace = kubernetes_namespace.goldmane_edge_aggregator.metadata[0].name
    labels = {
      app  = "goldmane-edge-aggregator"
      tier = local.tiers.aux
    }
  }
  spec {
    # Daily 08:00 Europe/London — aligns with the alert-digest cadence.
    schedule                      = "0 8 * * *"
    timezone                      = "Europe/London"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    starting_deadline_seconds     = 600

    job_template {
      metadata {
        labels = {
          app = "goldmane-edge-aggregator"
        }
        annotations = {
          # 7-day DB rotation: bounce the Job pod's stale env (Reloader rule).
          "secret.reloader.stakater.com/reload" = "goldmane-edges-db-creds"
        }
      }
      spec {
        # 4 retries and a 1h deadline: the wait below loops until Postgres
        # answers (the deadline is its cap), and is skipped if Kyverno itself
        # is down.
        backoff_limit              = 4
        active_deadline_seconds    = 3600
        ttl_seconds_after_finished = 86400

        template {
          metadata {
            labels = {
              app = "goldmane-edge-aggregator"
            }
            # A host restart on 2026-10-23 ran this while Postgres and DNS were
            # still starting, and it failed. Kyverno injects a wait-for init
            # container, so the pod waits for Postgres instead.
            annotations = {
              "dependency.kyverno.io/wait-for" = "${var.postgresql_host}:5432"
            }
          }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "OnFailure"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            container {
              name = "digest"
              # Placeholder :latest, as on the Deployment: each deploy sets
              # the build's tag here too (CI_SETS_IMAGE below).
              image = "ghcr.io/viktorbarzin/goldmane-edge-aggregator:latest"
              args  = ["digest"]

              env {
                name = "DATABASE_URL"
                value_from {
                  secret_key_ref {
                    name = "goldmane-edges-db-creds"
                    key  = "DATABASE_URL"
                  }
                }
              }
              env {
                name = "SLACK_WEBHOOK_URL"
                value_from {
                  secret_key_ref {
                    name = "goldmane-edges-slack"
                    key  = "SLACK_WEBHOOK_URL"
                  }
                }
              }
              env {
                name = "SLACK_CHANNEL"
                # Posts to #alerts. The dedicated #security channel was abandoned
                # 2026-06-25 — the shared alertmanager_slack_api_url webhook's
                # Slack app isn't a member of it (channel override 404s), so all
                # Slack (incl. alertmanager's security-lane alerts) consolidated
                # to #alerts. See docs/runbooks/goldmane-flow-trail.md.
                value = "#alerts"
              }

              resources {
                requests = {
                  cpu    = "10m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "64Mi"
                }
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1 (CronJob path): Kyverno mutates dns_config with ndots=2.
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config,
      spec[0].job_template[0].spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].job_template[0].spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: goldmane-edge-aggregator .woodpecker/deploy.yml
    ]
  }
}

# -----------------------------------------------------------------------------
# 7. Egress (default-deny consideration)
# -----------------------------------------------------------------------------
# Goldmane's own NetworkPolicy already allows INGRESS on 7443 from anywhere, so
# nothing is needed on the Goldmane side. No egress policy is declared here:
# this namespace is default-allow egress today. IF/WHEN it is brought under the
# wave-1 default-deny egress enforcement (per-namespace allowlists), add
# (Global)NetworkPolicy egress rules permitting:
#   - goldmane.calico-system.svc.cluster.local:7443 (the flow stream)
#   - pg-cluster-rw.dbaas.svc.cluster.local:5432    (Postgres)
#   - hooks.slack.com:443                            (digest -> Slack, internet)
#   - kube-dns / CoreDNS :53                         (DNS, every namespace)
