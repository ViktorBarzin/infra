variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "redis_host" { type = string }
variable "mysql_host" { type = string }
variable "postgresql_host" { type = string }


locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "paperless-ngx" {
  metadata {
    name = "paperless-ngx"
    labels = merge({
      tier = local.tiers.edge
    }, local.rg.ns_labels)
    # labels = {
    #   "istio-injection" : "enabled"
    # }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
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
      name      = "paperless-ngx-secrets"
      namespace = "paperless-ngx"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "paperless-ngx-secrets"
      }
      dataFrom = [{
        extract = {
          key = "paperless-ngx"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.paperless-ngx]
}
# Postgres credential, rotated weekly by the Vault database engine (static role
# `pg-paperless-ngx`). Separate from the ExternalSecret above because that one
# reads the KV path with dataFrom; this reads the database engine, which is a
# different ClusterSecretStore and a different refresh interval.
#
# The deployment carries a Reloader annotation for this secret. Without it the
# app keeps the old password after every rotation and fails auth, because
# PAPERLESS_DBPASS is read once at startup and never re-read.
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "paperless-ngx-db-creds"
      namespace = "paperless-ngx"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "paperless-ngx-db-creds"
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-paperless-ngx"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.paperless-ngx]
}

# The shared Redis as the ACL user paperless-ngx, db 0 as before: only this
# namespace's own key of Vault secret/redis/users (docs/runbooks/redis-acl.md).
# The secret_key_ref on PAPERLESS_REDIS is not optional, so a pod started
# before ESO has written the key waits for it.
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "paperless-ngx-redis"
      namespace = "paperless-ngx"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "paperless-ngx-redis"
        template = {
          engineVersion = "v2"
          data = {
            PAPERLESS_REDIS = "redis://paperless-ngx:{{ .password }}@${var.redis_host}:6379"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "paperless-ngx"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.paperless-ngx]
}


resource "kubernetes_persistent_volume_claim" "data_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "paperless-ngx-data-encrypted"
    namespace = kubernetes_namespace.paperless-ngx.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "80Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this, every TF apply tries to revert
    # to the spec value, K8s rejects the shrink, and the PVC ends up
    # in Terminating-but-in-use limbo.
    ignore_changes = [spec[0].resources[0].requests]
  }
}


resource "kubernetes_deployment" "paperless-ngx" {
  depends_on = [kubernetes_manifest.redis_external_secret]
  metadata {
    name      = "paperless-ngx"
    namespace = kubernetes_namespace.paperless-ngx.metadata[0].name
    labels = {
      app  = "paperless-ngx"
      tier = local.tiers.edge
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
      # The Postgres password rotates weekly and PAPERLESS_DBPASS is read once
      # at startup, so without this the app fails auth every seventh day.
      # PAPERLESS_REDIS is read once at startup too.
      "secret.reloader.stakater.com/reload" = "paperless-ngx-db-creds,paperless-ngx-redis"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "paperless-ngx"
      }
    }
    template {
      metadata {
        labels = {
          app = "paperless-ngx"
        }
        annotations = {
          # Waits on Postgres now, not MySQL. Left pointing at MySQL the pod
          # would block on a database it no longer uses, and would start
          # happily while the one it does use was down.
          "dependency.kyverno.io/wait-for" = "pg-cluster-rw.dbaas:5432,redis-master.redis:6379"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          # Terraform owns the tag; Renovate proposes bumps. 3.3.0 is what
          # Keel had rolled (as :3.3) when it was retired (2026-10-10).
          image = "ghcr.io/paperless-ngx/paperless-ngx:3.6.3"
          name  = "paperless-ngx"
          env {
            name = "PAPERLESS_REDIS"
            // If redis gets stuck, try deleting the locks files in log dir
            value_from {
              secret_key_ref {
                name = "paperless-ngx-redis"
                key  = "PAPERLESS_REDIS"
              }
            }
          }
          env {
            name  = "PAPERLESS_REDIS_PREFIX"
            value = "paperless-ngx"
          }
          # Moved off the shared MySQL onto pg-cluster on 2026-09-08. The old
          # MySQL database was kept as a fallback for a week and DROPPED on
          # 2026-09-19 (bead code-lile), reclaiming 908.8 MB on
          # mysql-standalone-0, which 17 other databases share. There is no
          # MySQL copy of the document set any more, so this is the only one.
          #
          # A final dump was taken first and is deliberately named so the
          # 14-day rotation in the mysql-backup CronJob cannot sweep it:
          # /backup/per-db/paperless-ngx/FINAL-before-drop_20260919T103948Z.sql.gz
          # on the dbaas-mysql-backup-host PVC, 147,829,942 bytes, gzip verified,
          # 74 CREATE TABLE and 939 INSERT statements.
          #
          # WHY, and do not undo this casually: paperless 3.x annotates every
          # row of the documents list with a correlated subquery resolving
          # effective_content, for a document-versions feature nothing here
          # uses (all 11,334 rows have root_document_id NULL). On MySQL that
          # query took 6,971 ms warm; on Postgres, same rows, same 319 MB of
          # text, it is 396 ms. Measured, not estimated, and upstream's own
          # numbers agree. Postgres TOASTs the content column out of line so a
          # subquery matching zero rows costs nothing; MySQL materialises it.
          #
          # Neither an index nor prefer_ordering_index=off fixes it, both were
          # tried and measured. The two upstream PRs that would have are one
          # closed unmerged (#13875) and one open draft (#13789).
          #
          # Database name uses underscores, unlike the hyphenated MySQL one,
          # to match every other role on this cluster.
          env {
            name  = "PAPERLESS_DBENGINE"
            value = "postgresql"
          }
          env {
            name  = "PAPERLESS_DBHOST"
            value = var.postgresql_host
          }
          env {
            name  = "PAPERLESS_DBNAME"
            value = "paperless_ngx"
          }
          env {
            name  = "PAPERLESS_DBUSER"
            value = "paperless_ngx"
          }
          # From the ExternalSecret, NOT a literal. The Vault static role
          # rotates this weekly and the Reloader annotation on this deployment
          # restarts the pod when it changes; a literal would work until the
          # first rotation and then fail auth.
          env {
            name = "PAPERLESS_DBPASS"
            value_from {
              secret_key_ref {
                name = "paperless-ngx-db-creds"
                key  = "password"
              }
            }
          }
          # REQUIRED from 3.0 onward. 2.20 fell back to the literal
          # "change-me" with a warning; 3.x raises ImproperlyConfigured at
          # settings import, so the container dies during init-migrations and
          # never starts a webserver. Generated 2026-09-07 and stored at Vault
          # secret/paperless-ngx -> secret_key, which the ExternalSecret pulls
          # in wholesale with dataFrom.
          #
          # Rotating it invalidates every existing session cookie and every
          # signed URL, so users get logged out. API tokens are unaffected
          # (they are DRF rows, not signed values).
          env {
            name = "PAPERLESS_SECRET_KEY"
            value_from {
              secret_key_ref {
                name = "paperless-ngx-secrets"
                key  = "secret_key"
              }
            }
          }
          env {
            name  = "PAPERLESS_CSRF_TRUSTED_ORIGINS"
            value = "https://paperless-ngx.viktorbarzin.me,https://pdf.viktorbarzin.me"
          }
          env {
            name  = "PAPERLESS_DEBUG"
            value = "false"
          }
          env {
            name  = "PAPERLESS_MEDIA_ROOT"
            value = "../data"
          }
          env {
            name  = "PAPERLESS_OCR_USER_ARGS"
            value = "{\"invalidate_digital_signatures\": true}"
          }
          # OCR language(s) used per document. bul+eng covers the Bulgarian
          # (Cyrillic) + English document set being imported (e.g. emo's
          # archive). Multiple langs => tesseract tries all; "+" not " ".
          env {
            name  = "PAPERLESS_OCR_LANGUAGE"
            value = "bul+eng"
          }
          # Language data packages installed at container start (space-
          # separated). The image ships eng (+deu/fra/ita/spa); bul must be
          # apt-installed here so OCR_LANGUAGE=bul+eng resolves.
          env {
            name  = "PAPERLESS_OCR_LANGUAGES"
            value = "bul eng"
          }
          # Office/email documents (.doc/.docx/.xls/.xlsx/.ppt/.pptx/.odt/.eml/
          # .msg) are converted via Apache Tika (text+metadata) + Gotenberg
          # (-> PDF) so paperless can archive/OCR/index them. Needed for emo's
          # work-PC document set (~4.9k Office files). Endpoints = the tika /
          # gotenberg deployments defined below in this stack.
          env {
            name  = "PAPERLESS_TIKA_ENABLED"
            value = "1"
          }
          env {
            name  = "PAPERLESS_TIKA_ENDPOINT"
            value = "http://tika.paperless-ngx.svc.cluster.local:9998"
          }
          env {
            name  = "PAPERLESS_TIKA_GOTENBERG_ENDPOINT"
            value = "http://gotenberg.paperless-ngx.svc.cluster.local:3000"
          }
          # Skip the redundant OCR'd archive PDF for inputs that already carry a
          # text layer (born-digital PDFs + office->PDF via Gotenberg). Kept as
          # standing config after the 2026-06/07 Emo bulk import: big speed/IO
          # saver, harmless for scanned docs (they still OCR+archive).
          #
          # Renamed in 3.0, which decoupled OCR control from archive control.
          # PAPERLESS_OCR_SKIP_ARCHIVE_FILE still parsed but did nothing, and
          # 3.1.3 says so at startup: "is set but has no effect". "auto" is the
          # 3.x spelling of the old "with_text" and is also the default; it is
          # written out so the intent survives a future default change.
          env {
            name  = "PAPERLESS_ARCHIVE_FILE_GENERATION"
            value = "auto"
          }
          # Granian web workers. The image defaults this to 1
          # (/etc/s6-overlay/s6-rc.d/svc-webserver/run), so a single slow
          # request blocks the whole page load: measured 2026-09-07, the
          # documents list fired 13 API calls that queued behind one 10.7s
          # /api/tasks/ response instead of overlapping. 3 keeps headroom under
          # the 8Gi ceiling (1 worker sat at ~2.1Gi with celery alongside).
          env {
            name  = "PAPERLESS_WEBSERVER_WORKERS"
            value = "3"
          }
          # Reject a file whose checksum matches any existing document, across
          # all owners. 3.x consumes duplicates by default; the mailbox poll
          # (ADR-0029) re-reads mail whose attachments were already imported, so
          # without this every overlap became a second copy. Viktor, 2026-10-09:
          # one copy per document, first owner wins.
          env {
            name  = "PAPERLESS_CONSUMER_DELETE_DUPLICATES"
            value = "true"
          }
          # Native AI suggestions (3.x), replacing paperless-ai (scaled to 0
          # 2026-10-12). Uses the local qwen3-8b on llama-swap so Emo's
          # documents stay in the cluster. openai-like forces tool calling;
          # no API key is needed (the client falls back to a placeholder).
          # PAPERLESS_AI_LLM_CONTEXT_SIZE is a prompt budget, not llama-swap's
          # -c (8192). Paperless trims the document text and the similar-document
          # context against it separately, counts with a different tokenizer
          # than qwen, and adds ~1100 tokens of template and tool schema. At
          # 8192, 2 of 20 test documents overflowed llama-swap (8379 and 9399
          # tokens). Measured 2026-10-12 on the 100 longest documents with
          # qwen's own tokenizer: largest prompt 7502 tokens at 4096, 6786 at
          # 3072, 4663 at 2048. 2048 leaves ~2400 tokens of headroom. Raising
          # -c instead does not fit on the shared T4 (see stacks/llama-cpp).
          # No embedding backend: similar
          # documents come from the Tantivy index, so no extra RAM in a pod
          # that has OOMed at 8Gi. Output language unset so titles stay in the
          # document's own language. A Document Added workflow (id 3, created
          # in the UI/API, not here) applies document type and tags only;
          # titles and correspondents stay as they arrive (Viktor, 2026-10-12).
          env {
            name  = "PAPERLESS_AI_ENABLED"
            value = "true"
          }
          env {
            name  = "PAPERLESS_AI_LLM_BACKEND"
            value = "openai-like"
          }
          env {
            name  = "PAPERLESS_AI_LLM_ENDPOINT"
            value = "http://llama-swap.llama-cpp.svc.cluster.local:8080/v1"
          }
          env {
            name  = "PAPERLESS_AI_LLM_MODEL"
            value = "qwen3-8b"
          }
          env {
            name  = "PAPERLESS_AI_LLM_REQUEST_TIMEOUT"
            value = "180"
          }
          env {
            name  = "PAPERLESS_AI_LLM_CONTEXT_SIZE"
            value = "2048"
          }
          volume_mount {
            name       = "data"
            mount_path = "/usr/src/paperless/data"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "2Gi"
            }
            limits = {
              # 8Gi is the per-container ceiling of the tier-defaults LimitRange
              # (shared across the edge tier — don't raise just for this). Ample
              # for 6 workers: 4 workers measured ~1.3Gi under full OCR load.
              memory = "8Gi"
            }
          }

          port {
            container_port = 8000
          }

          # This Deployment had no probes at all until 2026-09-07, so the only
          # health signal was "the s6 supervisor is still running" — which it
          # is even when every service under it failed. A 3.1.3 rollout whose
          # container died at init-migrations reported Ready=true for minutes
          # while every request 502'd, and the rollout was recorded a success.
          #
          # The startup probe carries the long budget: this container installs
          # tesseract language packs, runs Django migrations, and rebuilds the
          # search index when the schema changes.
          #
          # 40 minutes, and that is measured rather than padded. The 2.20 -> 3.x
          # upgrade runs migration 0016_sha256_checksums, which re-reads every
          # document off the encrypted volume to rehash it: 11,334 files at
          # about 10 per second is 19 minutes on its own, before the remaining
          # nine migrations and the search index rebuild. A 10-minute budget
          # killed it at 8% on the first attempt.
          #
          # A probe cannot be changed on a running pod, so raising this mid-way
          # costs the whole migration and starts it again. Size it for the
          # slowest thing this container ever does at boot, not the usual case.
          startup_probe {
            http_get {
              path = "/accounts/login/"
              port = 8000
            }
            period_seconds    = 10
            failure_threshold = 240
          }
          readiness_probe {
            http_get {
              path = "/accounts/login/"
              port = 8000
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 3
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "paperless-ngx" {
  metadata {
    name      = "paperless-ngx"
    namespace = kubernetes_namespace.paperless-ngx.metadata[0].name
    labels = {
      "app" = "paperless-ngx"
    }
  }

  spec {
    selector = {
      app = "paperless-ngx"
    }
    port {
      name        = "http"
      target_port = 8000
      port        = 80
      protocol    = "TCP"
    }
  }
}

# --- Tika + Gotenberg: Office/email -> text/PDF conversion for paperless ---
# Apache Tika extracts text+metadata; Gotenberg renders Office formats to PDF.
# Paperless routes Office/email docs through these (PAPERLESS_TIKA_* above).
# Stateless (no PVC), pinned images. 1 replica each at steady state (they were
# scaled to 3x/2x for the 2026-06/07 Emo bulk import and reverted after).
resource "kubernetes_deployment" "gotenberg" {
  metadata {
    name      = "gotenberg"
    namespace = kubernetes_namespace.paperless-ngx.metadata[0].name
    labels = {
      app  = "gotenberg"
      tier = local.tiers.edge
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "gotenberg"
      }
    }
    template {
      metadata {
        labels = {
          app = "gotenberg"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          # Held on 8.x (renovate.json5 allowedVersions "<9"): Gotenberg 9
          # rejects the 'pdfa' form field paperless's client still sends, so
          # every office-file consume failed on 9.x (infra#220).
          image = "gotenberg/gotenberg:8.40.0"
          name  = "gotenberg"
          # docker-compose `command:` == k8s `args` (overrides CMD, keeps the
          # image's tini ENTRYPOINT). Paperless's recommended hardening flags.
          args = [
            "gotenberg",
            "--chromium-disable-javascript=true",
            "--chromium-allow-list=file:///tmp/.*",
          ]
          port {
            container_port = 3000
          }
          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            limits = {
              memory = "1536Mi"
            }
          }
          readiness_probe {
            http_get {
              path = "/health"
              port = 3000
            }
            initial_delay_seconds = 5
            period_seconds        = 15
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "gotenberg" {
  metadata {
    name      = "gotenberg"
    namespace = kubernetes_namespace.paperless-ngx.metadata[0].name
    labels = {
      app = "gotenberg"
    }
  }
  spec {
    selector = {
      app = "gotenberg"
    }
    port {
      name        = "http"
      port        = 3000
      target_port = 3000
      protocol    = "TCP"
    }
  }
}

resource "kubernetes_deployment" "tika" {
  metadata {
    name      = "tika"
    namespace = kubernetes_namespace.paperless-ngx.metadata[0].name
    labels = {
      app  = "tika"
      tier = local.tiers.edge
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "tika"
      }
    }
    template {
      metadata {
        labels = {
          app = "tika"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          image = "docker.io/apache/tika:3.4.0.0"
          name  = "tika"
          port {
            container_port = 9998
          }
          resources {
            requests = {
              cpu    = "50m"
              memory = "512Mi"
            }
            limits = {
              memory = "1Gi"
            }
          }
          readiness_probe {
            http_get {
              path = "/tika"
              port = 9998
            }
            initial_delay_seconds = 10
            period_seconds        = 15
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "tika" {
  metadata {
    name      = "tika"
    namespace = kubernetes_namespace.paperless-ngx.metadata[0].name
    labels = {
      app = "tika"
    }
  }
  spec {
    selector = {
      app = "tika"
    }
    port {
      name        = "http"
      port        = 9998
      target_port = 9998
      protocol    = "TCP"
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Paperless has a mobile app (`Paperless`) that uses /api/* with token
  # auth. The app can't follow Authentik 302s. Paperless's own login
  # gates the web UI.
  # auth = "app": Paperless mobile app uses /api/* with token auth; Paperless enforces app-layer login for web UI; backend manages authentication.
  auth            = "app"
  namespace       = kubernetes_namespace.paperless-ngx.metadata[0].name
  name            = "paperless-ngx"
  service_name    = "paperless-ngx"
  host            = "pdf"
  dns_type        = "proxied"
  tls_secret_name = var.tls_secret_name
  port            = 80
  extra_annotations = {
    "gethomepage.dev/enabled"     = "true"
    "gethomepage.dev/description" = "Document library"
    "gethomepage.dev/group"       = "Productivity"
    "gethomepage.dev/icon" : "paperless-ngx.png"
    "gethomepage.dev/name"        = "Paperless-ngx"
    "gethomepage.dev/widget.type" = "paperlessngx"
    "gethomepage.dev/widget.url"  = "http://paperless-ngx.paperless-ngx.svc.cluster.local"
    # "gethomepage.dev/widget.token"    = var.homepage_token
    # Placeholders that Homepage fills from its HOMEPAGE_VAR_* env (ExternalSecret
    # homepage-widget-secrets in stacks/homepage), so no state holds them.
    "gethomepage.dev/widget.username" = "{{HOMEPAGE_VAR_PAPERLESS_USERNAME}}"
    "gethomepage.dev/widget.password" = "{{HOMEPAGE_VAR_PAPERLESS_PASSWORD}}"
    "gethomepage.dev/widget.fields"   = "[\"total\"]"
    "gethomepage.dev/pod-selector"    = ""
    # gethomepage.dev/weight: 10 # optional
    # gethomepage.dev/instance: "public" # optional
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
