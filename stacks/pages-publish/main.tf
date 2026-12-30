# === pages-publish — pages.viktorbarzin.me publishing API ===
#
# Lets any devvm user publish markdown to pages.viktorbarzin.me from a locked
# account. The client POSTs raw markdown + a bearer token; the service resolves
# the publishing user FROM THE TOKEN ONLY (never the request body), renders it
# via the repo's tools/render.py into <user>/ (or shared/), and commits +
# pushes to the PRIVATE Forgejo repo viktor/pages, whose root is the site. The
# learn pod git-syncs that repo and serves the page ~30s later. Bearer-token
# API → auth = "none" (Authentik would break clients). Until 2026-11-03 the
# target was the pages/ subdir of the GitHub monorepo, dissolved that day.
#
# App source + image: pages-publish/ → ghcr.io/viktorbarzin/pages-publish:<sha>
# (GHA, ADR-0002); the build triggers .woodpecker/first-party-deploy.yml, which
# rolls this deployment.
#
# Vault secret/pages-publish carries:
#   - api_keys   : JSON {user: token} map → env PAGES_API_KEYS. The user KEYS
#                  MUST match the learn Caddyfile's per-user dir names
#                  (wizard/, emo/) — i.e. {"wizard": "...", "emo": "..."}
#                  — NOT the Authentik usernames, or served pages 404.
#   - bundle_keys: JSON {token: {"user": ..., "slug": ...}} → env
#                  PAGES_BUNDLE_KEYS. Each token may only POST /publish-bundle,
#                  into <user>/<slug>/. "{}" since the Showcase was retired
#                  (ADR-0044); the key must stay, ESO reads it.
#   - forgejo_deploy_key : SSH private key, a READ+WRITE deploy key on Forgejo
#                  viktor/pages ("pages-publish (read-write)"), mounted 0400
#                  at /etc/pages-deploy/id_ed25519 (never env). The older
#                  deploy_key property held the GitHub monorepo key.
#
# NOTE (team lead): this stack dir also needs the standard sibling scaffolding
# copied in — tiers.tf, providers.tf, backend.tf, cloudflare_provider.tf — and a
# terragrunt.hcl (include "root" + deps platform, vault, external-secrets;
# mirror stacks/claude-agent-service/terragrunt.hcl).

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals {
  namespace = "pages-publish"
  image     = "ghcr.io/viktorbarzin/pages-publish"
  # The build running on 2026-10-12; CI sets the live tag, so this is used
  # only on a recreate.
  image_tag = "a391ec7fdceba06da07f79b65de6fef5aded1396"
  labels    = { app = "pages-publish" }
}

# --- Namespace ---

locals {
  rg = local.restart_groups.user_facing # the restart group of every namespace and pod here
}

resource "kubernetes_namespace" "pages_publish" {
  metadata {
    name = local.namespace
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# --- Secrets: PAGES_API_KEYS (env) + deploy key (mounted 0400 file) ---

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "pages-publish-secrets"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "pages-publish-secrets"
      }
      data = [
        {
          secretKey = "PAGES_API_KEYS"
          remoteRef = {
            key      = "pages-publish"
            property = "api_keys"
          }
        },
        {
          secretKey = "PAGES_BUNDLE_KEYS"
          remoteRef = {
            key      = "pages-publish"
            property = "bundle_keys"
          }
        },
        {
          # SSH deploy key (read+write Forgejo viktor/pages). Projected as a
          # FILE at /etc/pages-deploy/id_ed25519 (mode 0400) below — deliberately
          # NOT surfaced via env_from, so the private key never lands in the
          # process environment (/proc/<pid>/environ).
          secretKey = "deploy_key"
          remoteRef = {
            key      = "pages-publish"
            property = "forgejo_deploy_key"
          }
        },
      ]
    }
  }
  depends_on = [kubernetes_namespace.pages_publish]
}

# --- Per-link saved state (2026-12-16, ADR-0042 amendment) ---
#
# A Bundle published with --state lets whoever holds one of its public links
# keep up to 4096 bytes of text (app/state.py), read and written through
# pages.viktorbarzin.me/_state/<token> (module "ingress_state" below). One file
# per link. It must outlive the pod and stay out of git, so it is not in the
# /repo emptyDir clone. NFS, like prep-sync's store in stacks/learn: plain
# files, no locking, a few KB, picked up by the NFS backup chain.
resource "kubernetes_persistent_volume_claim" "state" {
  metadata {
    name      = "pages-publish-state"
    namespace = local.namespace
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "nfs-pve"
    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
  wait_until_bound = false
  depends_on       = [kubernetes_namespace.pages_publish]
}

# --- Deployment ---

resource "kubernetes_deployment" "pages_publish" {
  metadata {
    name      = "pages-publish"
    namespace = local.namespace
    labels    = local.labels
    # Own image (ADR-0002), built by .github/workflows/build-pages-publish.yml,
    # whose last step runs .woodpecker/first-party-deploy.yml to set the
    # :<sha> tag (CI_SETS_IMAGE below). Keel rolled this deployment by
    # polling :latest until it was retired in 2026-10.
  }

  spec {
    replicas = 1
    # Single writer: /repo is a per-pod emptyDir clone, so one replica avoids
    # concurrent clone/push races across pods. In-process lock serializes
    # publishes within the pod.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.labels
    }
    template {
      metadata {
        labels = local.labels
      }
      spec {
        priority_class_name = local.rg.class
        # Non-root. fsGroup 10001 makes the emptyDir /repo writable and the
        # 0400 deploy-key secret group-readable by this uid; the key stays
        # root-owned so OpenSSH doesn't reject it as "too open".
        security_context {
          run_as_user  = 10001
          run_as_group = 10001
          fs_group     = 10001
        }

        # Private ghcr image → pull via the Kyverno-synced ghcr-credentials
        # (without it the pod would depend on fragile node-level ghcr creds).
        image_pull_secrets {
          name = "ghcr-credentials"
        }

        # The NFS provisioner makes the volume's dir root-owned 0755, and
        # fsGroup does not apply to NFS, so uid 10001 could not write it.
        # The export admits root, so a root init container hands it over.
        init_container {
          name    = "state-owner"
          image   = "busybox:1.38@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4"
          command = ["sh", "-c", "chown 10001:10001 /state && chmod 0700 /state"]
          security_context {
            run_as_user  = 0
            run_as_group = 0
          }
          volume_mount {
            name       = "state"
            mount_path = "/state"
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "16Mi"
            }
            limits = {
              memory = "32Mi"
            }
          }
        }

        container {
          name  = "pages-publish"
          image = "${local.image}:${local.image_tag}"

          port {
            container_port = 8080
          }

          # PAGES_API_KEYS by secret_key_ref (not env_from) so ONLY the api-keys
          # value becomes an env var — the deploy key is a file mount, not env.
          env {
            name = "PAGES_API_KEYS"
            value_from {
              secret_key_ref {
                name = "pages-publish-secrets"
                key  = "PAGES_API_KEYS"
              }
            }
          }
          env {
            name = "PAGES_BUNDLE_KEYS"
            value_from {
              secret_key_ref {
                name = "pages-publish-secrets"
                key  = "PAGES_BUNDLE_KEYS"
              }
            }
          }
          env {
            name  = "REPO_DIR"
            value = "/repo"
          }
          env {
            name  = "DEPLOY_KEY_PATH"
            value = "/etc/pages-deploy/id_ed25519"
          }
          env {
            name  = "PAGES_STATE_DIR"
            value = "/state"
          }
          # If the plans/->pages/ renderer migration is not yet live at deploy,
          # uncomment these to target the current on-disk renderer:
          # env {
          #   name  = "RENDER_SCRIPT"
          #   value = "/repo/plans/tools/render.py"
          # }
          # env {
          #   name  = "RENDER_DIR_FLAG"
          #   value = "--plans-dir"
          # }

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
            name       = "repo"
            mount_path = "/repo"
          }
          volume_mount {
            name       = "deploy-key"
            mount_path = "/etc/pages-deploy"
            read_only  = true
          }
          volume_mount {
            name       = "state"
            mount_path = "/state"
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            # 1536Mi since 2026-12-13: a publish may carry 150 MiB of files
            # (app/bundles.py), which arrive as ~209 MB of base64 JSON. A
            # local run of the app plus its git children peaked at 917 MiB
            # republishing one (README, "Bundles for every user").
            # History: 768Mi for 25 MiB publishes from 2026-11-12; a ~4.5 MB
            # markdown page OOM-killed it at 128Mi on 2026-11-05 (infra#165).
            limits = {
              memory = "1536Mi"
            }
          }
        }

        volume {
          name = "repo"
          empty_dir {}
        }
        volume {
          name = "state"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.state.metadata[0].name
          }
        }
        volume {
          name = "deploy-key"
          secret {
            secret_name = "pages-publish-secrets"
            # Project ONLY the deploy_key value → id_ed25519; PAGES_API_KEYS is
            # not mounted (it's an env var). 0400 so ssh accepts the key.
            items {
              key  = "deploy_key"
              path = "id_ed25519"
            }
            default_mode = "0400"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      metadata[0].labels["tier"], # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }

  depends_on = [kubernetes_manifest.external_secret]
}

# --- Service ---

resource "kubernetes_service" "pages_publish" {
  metadata {
    name      = "pages-publish"
    namespace = local.namespace
    labels    = local.labels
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

# --- Ingress: pages-publish.viktorbarzin.me ---

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": bearer-token API, Authentik would break programmatic clients
  auth           = "none"
  dns_type       = "proxied"
  namespace      = local.namespace
  name           = "pages-publish"
  homepage_group = "Productivity"
  # No Turnstile gate: machine-only API (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile = false
  # Route to the Service's 8080 (svc-builder put it on 8080, not the
  # ingress_factory default 80) — otherwise Traefik can't resolve the backend
  # port and POST /publish returns a stray 405 while GET falls through.
  port            = 8080
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/description" = "Publishing API behind pages.viktorbarzin.me"
  }
}

# --- Ingress: pages.viktorbarzin.me/_state/ ---
#
# The pages shell's pages:state bridge (stacks/learn/pages-shell.html) calls
# GET and PUT /_state/<token> on its own host, so no CORS is needed and the app
# sends none. A carve-out of the gated host like /p/ in stacks/learn: same
# host, longer path, explicit priority. dns_type = "none" because
# pages.viktorbarzin.me already has its record.
module "ingress_state" {
  source          = "../../modules/kubernetes/ingress_factory"
  name            = "pages-state"
  host            = "pages"
  ingress_path    = ["/_state/"]
  service_name    = kubernetes_service.pages_publish.metadata[0].name
  port            = 8080
  namespace       = local.namespace
  tls_secret_name = var.tls_secret_name
  # auth = "none": a public link's viewer is not signed in; the 128-bit link token in the path is the gate, as for /p/ itself.
  auth = "none"
  # Called by fetch() from the shell; a challenge page would only break it.
  turnstile = false
  # A JSON endpoint, not a page: the anti-AI middleware inspects user agents.
  anti_ai_scraping = false
  dns_type         = "none"
  external_monitor = false
  # A value is at most 4096 bytes; the app checks exactly, this stops a flood early.
  max_body_size = "16k"
  extra_annotations = {
    "traefik.ingress.kubernetes.io/router.priority" = "200"
    "gethomepage.dev/enabled"                       = "false"
  }
}
