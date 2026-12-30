variable "tls_secret_name" {}
variable "tier" { type = string }
# ADR-0066: the restart group of this module's namespace and pods, one entry of
# local.restart_groups from the stack root (terragrunt.hcl generates it).
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}
variable "nfs_server" { type = string }

resource "kubernetes_namespace" "aiostreams" {
  metadata {
    name = "aiostreams"
    labels = merge({
      "istio-injection" : "disabled"
      # The module's own tier, which its pods already carry; the namespace
      # lacked it, so Kyverno injected no priority class (found 2026-10-02).
      tier = var.tier
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "random_id" "secret_key" {
  byte_length = 32 # 32 bytes × 2 hex chars = 64 hex characters
}

resource "kubernetes_config_map" "rd_blocked_names" {
  metadata {
    name      = "rd-blocked-names"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
  }
  data = {
    "rd_blocked_names.py" = file("${path.module}/files/rd_blocked_names.py")
  }
}

# The download-row addon's install URL is https://aiostreams-download.viktorbarzin.me/<token>/manifest.json.
# The token is its only gate, as AIOStreams' encryptedPassword is for its own
# install URLs: whoever has it gets links that play through Real-Debrid.
resource "random_id" "download_row_token" {
  byte_length = 24
}

resource "kubernetes_secret" "download_row" {
  metadata {
    name      = "download-row"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
  }
  data = {
    DOWNLOAD_ROW_TOKEN = random_id.download_row_token.hex
  }
}

resource "kubernetes_config_map" "download_row" {
  metadata {
    name      = "download-row"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
  }
  data = {
    "download_row.py" = file("${path.module}/files/download_row.py")
  }
}

# The P2P via Sofia addon's install URL is https://aiostreams-p2p.viktorbarzin.me/<token>/manifest.json.
# The token is its only gate: whoever has it can play torrents through the
# Sofia streaming server.
resource "random_id" "p2p_row_token" {
  byte_length = 24
}

resource "kubernetes_secret" "p2p_row" {
  metadata {
    name      = "p2p-row"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
  }
  data = {
    P2P_ROW_TOKEN = random_id.p2p_row_token.hex
  }
}

resource "kubernetes_config_map" "p2p_row" {
  metadata {
    name      = "p2p-row"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
  }
  data = {
    "p2p_row.py" = file("${path.module}/files/p2p_row.py")
  }
}

# The catalog-marks addon's install URLs are
# https://aiostreams-marks.viktorbarzin.me/<token>/w/<base64url upstream manifest URL>/manifest.json.
# The token is its only gate: whoever has it can read the rows and the queue's results.
resource "random_id" "catalog_marks_token" {
  byte_length = 24
}

resource "kubernetes_secret" "catalog_marks" {
  metadata {
    name      = "catalog-marks"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
  }
  data = {
    CATALOG_MARKS_TOKEN = random_id.catalog_marks_token.hex
  }
}

resource "kubernetes_config_map" "catalog_marks" {
  metadata {
    name      = "catalog-marks"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
  }
  data = {
    "catalog_marks.py" = file("${path.module}/files/catalog_marks.py")
  }
}

# AIOStreams' Postgres connection string, from Vault secret/servarr.
resource "kubernetes_manifest" "db_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "aiostreams-db"
      namespace = kubernetes_namespace.aiostreams.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = { name = "aiostreams-db" }
      data = [
        { secretKey = "DATABASE_URI", remoteRef = { key = "servarr", property = "aiostreams_database_connection_string" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.aiostreams]
}

resource "kubernetes_deployment" "aiostreams" {
  metadata {
    name      = "aiostreams"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
    labels = {
      app  = "aiostreams"
      tier = var.tier
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "aiostreams"
      }
    }
    template {
      metadata {
        labels = {
          app = "aiostreams"
        }
        annotations = {
          # Roll the pod when the sidecar script changes.
          "checksum/rd-blocked-names" = sha1(file("${path.module}/files/rd_blocked_names.py"))
          "checksum/download-row"     = sha1(file("${path.module}/files/download_row.py"))
          "checksum/p2p-row"          = sha1(file("${path.module}/files/p2p_row.py"))
          "checksum/catalog-marks"    = sha1(file("${path.module}/files/catalog_marks.py"))
          # AIOSTREAMS_AUTH is read only at start: change this when the account
          # list in kubernetes_manifest.auth_secret changes, to roll the pod.
          "aiostreams-auth-users" = "proxy,viktor"
          # kubernetes-pods job scrapes the sidecar's /metrics (RdBlockedNamesStale).
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "8081"
          "prometheus.io/path"   = "/metrics"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        # Caches and re-downloadable data write no WAL (2026-12-27,
        # docs/plans/2026-12-27-postgres-wal-reduction.md): each anime database
        # refresh deletes and re-inserts ~517k rows, about 13% of the CNPG
        # cluster's WAL. UNLOGGED tables are not in the WAL archive, the base
        # backups or the replicas, and a crash or failover empties them.
        # anime_build goes with them: it records the stored build, so with it
        # empty too AIOStreams sees no build and rebuilds at its next refresh
        # instead of trusting a record of rows that are gone. User configs and
        # everything else stay logged. Tables the app creates later (a fresh
        # database) are set at the next pod start; an unlogged one is skipped.
        init_container {
          name  = "pg-unlogged"
          image = "postgres:19.0-alpine"
          command = ["sh", "-c", <<-EOT
            set -eu
            for t in cache anime_records anime_ids anime_synonyms anime_build distributed_locks; do
              p=$(psql "$DATABASE_URI" -v ON_ERROR_STOP=1 -Atc "SELECT relpersistence FROM pg_class WHERE oid = to_regclass('public.$t')")
              if [ "$p" = "p" ]; then
                psql "$DATABASE_URI" -v ON_ERROR_STOP=1 -qc "ALTER TABLE public.$t SET UNLOGGED"
                echo "$t set UNLOGGED"
              else
                echo "$t: $${p:-missing}"
              fi
            done
          EOT
          ]
          env {
            name = "DATABASE_URI"
            value_from {
              secret_key_ref {
                name = "aiostreams-db"
                key  = "DATABASE_URI"
              }
            }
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
        # The Loop (modules/kubernetes/loop, ADR-0069): the stremio-torrent-guard
        # task, which was an hourly CronJob until 2026-12-30. loop-install puts
        # supercronic and the crontab into the shared /loop folder; the "loop"
        # container below runs them.
        image_pull_secrets {
          name = module.loop.image_pull_secret
        }
        init_container {
          name  = module.loop.init.name
          image = module.loop.init.image
          args  = module.loop.init.args
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
          }
        }
        container {
          # RENOVATE (ADR-0030): stay on vX.Y.Z tags. Keel and Renovate cannot order
          # dated nightly tags, which is why this sat on May's build for five months.
          # Since v2.35.0 AIOStreams refuses a database migrated by a newer build, so
          # a rollback needs the pre-upgrade pg_dump restored, not just the old tag.
          # On 2026-10-14 the rails reverted v2.36.0 after it had applied migrations
          # 43-46, and v2.35.9 then crash-looped for 20 hours; v2.36.0 was rolled
          # forward by hand.
          image = "viren070/aiostreams:v2.39.3"
          name  = "aiostreams"
          port {
            container_port = 3000
          }
          readiness_probe {
            # Startup takes ~45s (migrations, then the anime database rebuild)
            # before the port opens. Without this probe the rollout counted as
            # converged at once, the rails' verify hit a 502 mid-startup, and the
            # revert left the database ahead of the image (2026-10-14).
            # /api/v1/health also pings Postgres.
            http_get {
              path = "/api/v1/health"
              port = 3000
            }
            period_seconds    = 10
            failure_threshold = 3
          }
          env {
            # The built-in proxy always emits BASE_URL/api/v1/proxy/..., and
            # Cloudflare's CDN terms bar video on proxied hosts, so BASE_URL is
            # the grey-cloud host (module.ingress_direct). The proxied host
            # keeps serving the configure page and every existing install.
            # Why the proxy exists: docs/research/2026-11-11-aiostreams-rd-proxy-for-emo.md.
            name  = "BASE_URL"
            value = "https://aiostreams-direct.viktorbarzin.me"
          }
          env {
            # One proxy-only account; Viktor's config authenticates the built-in
            # proxy as it. Setting this also enables /login, but
            # AIOSTREAMS_AUTH_REQUIRED stays false, so the configure page is
            # public as before.
            name = "AIOSTREAMS_AUTH"
            value_from {
              secret_key_ref {
                name = "aiostreams-auth"
                key  = "AIOSTREAMS_AUTH"
              }
            }
          }
          env {
            # Users not listed here default to admin.
            name  = "AIOSTREAMS_AUTH_PERMISSIONS"
            value = "proxy=proxy"
          }
          env {
            # Uplink guard: at most two proxied streams at once in total. Each
            # one is London playback leaving through the ~148 Mbit/s Sofia uplink.
            name  = "STREAMS_CONNECTION_LIMITS"
            value = "**:2"
          }
          env {
            name  = "SECRET_KEY"
            value = random_id.secret_key.hex
          }
          env {
            name = "DATABASE_URI"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.db_secret.manifest.spec.target.name
                key  = "DATABASE_URI"
              }
            }
          }
          env {
            # Cache stream-response payloads for 1h. Default is -1 (disabled),
            # which made every Stremio request hit all 5 upstream addons live —
            # slow, and contributed to the perceived empty-list issue when an
            # upstream was slow/erroring. 1h is short enough that RD cache
            # invalidations are picked up quickly.
            name  = "STREAM_CACHE_TTL"
            value = "3600"
          }
          env {
            # Whitelisted regex sync URLs. Vidhin's regexes.json contains release-group
            # patterns (TRaSH Guides-aligned). The localhost one is the
            # rd-blocked-names sidecar below: Real-Debrid's blocked release names,
            # read by the user config's syncedExcludedRegexUrls.
            name = "WHITELISTED_REGEX_PATTERNS_URLS"
            value = jsonencode([
              "https://raw.githubusercontent.com/Vidhin05/Releases-Regex/main/English/regexes.json",
              "http://localhost:8081/rd-blocked-names.json",
            ])
          }
          env {
            # Whitelisted SEL (Stream Expression Language) sync URLs. Stream-expression
            # files (Vidhin's ranked expressions + Tamtaro's ISE/PSE/ESE) go here, NOT
            # in WHITELISTED_REGEX_PATTERNS_URLS — AIOStreams validates each field
            # against the correct whitelist.
            name = "WHITELISTED_SEL_URLS"
            value = jsonencode([
              "https://raw.githubusercontent.com/Vidhin05/Releases-Regex/main/English/expressions.json",
              "https://raw.githubusercontent.com/Tam-Taro/SEL-Filtering-and-Sorting/main/AIOStreams-SyncedURLs/Tamtaro-synced-ISEs.json",
              "https://raw.githubusercontent.com/Tam-Taro/SEL-Filtering-and-Sorting/main/AIOStreams-SyncedURLs/Tamtaro-synced-PSEs.json",
              "https://raw.githubusercontent.com/Tam-Taro/SEL-Filtering-and-Sorting/main/AIOStreams-SyncedURLs/Tamtaro-synced-ESEs-standard.json",
            ])
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }
          resources {
            # Request 768Mi -> 512Mi on 2026-11-02, after the k8s upgrade drain could not place evicted pods: 30-day peak working set 409Mi,
            # p95 324Mi. Limit unchanged.
            requests = {
              cpu    = "25m"
              memory = "512Mi"
            }
            limits = {
              memory = "768Mi"
            }
          }
        }
        container {
          # Keeps Real-Debrid's blocked release names current. Since May 2026 RD
          # refuses (HTTP 451) files whose names carry certain tags, and changes
          # that list every few weeks; Debrid Media Manager re-measures it in
          # src/utils/deInfringe.ts. This fetches that file every 6h, refuses an
          # update that would hide ordinary names, keeps the last good list in
          # /app/data, and serves it on :8081 for AIOStreams' synced exclude list.
          # Standard library only, so nothing is installed at start.
          # Tests: cd files && python3 -m unittest test_rd_blocked_names
          name    = "rd-blocked-names"
          image   = "docker.io/library/python:3.15.3-alpine"
          command = ["python3", "-u", "/scripts/rd_blocked_names.py"]
          port {
            container_port = 8081
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8081
            }
            period_seconds = 30
          }
          volume_mount {
            name       = "rd-blocked-names-script"
            mount_path = "/scripts"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }
          resources {
            requests = {
              cpu    = "5m"
              memory = "24Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }
        container {
          # A Stremio addon that adds "Download" rows to each film or episode:
          # it asks AIOStreams on localhost for Viktor's streams and returns a
          # recommended file (1080p first, up to 6 GB, English-only audio first)
          # plus the smallest and a larger file per resolution, as externalUrl
          # rows with the proxied links, ending in a clean file name. The
          # browser saves the file and VLC plays it offline on the London
          # tablet. Its own tab instead of AIOStreams' externalDownloads, which
          # adds a row under every stream. It also serves an "On the tablet"
          # catalog and "On the tablet" rows from the file list the devvm sends.
          # Standard library only, so nothing is installed at start.
          # Tests: cd files && python3 -m unittest test_download_row
          name    = "download-row"
          image   = "docker.io/library/python:3.15.3-alpine"
          command = ["python3", "-u", "/scripts/download_row.py"]
          port {
            container_port = 8082
          }
          env {
            name  = "PORT"
            value = "8082"
          }
          env {
            # Variant "download" of Viktor's AIOStreams config (user config, not
            # Terraform): it lifts resultLimits, which keep 3 files per
            # resolution, mostly remuxes, and so hide the small files.
            name  = "AIOSTREAMS_VARIANT"
            value = "download"
          }
          env {
            # Titles for the filename check, which drops mislabeled torrents.
            # AIOStreams' own title matching needs a TMDB key we do not have.
            name  = "CINEMETA_BASE"
            value = "http://cinemeta-proxy.stremio.svc.cluster.local"
          }
          env {
            # Where the ⬇ rows' confirm page lives (module.ingress_download).
            name  = "PUBLIC_URL"
            value = "https://aiostreams-download.viktorbarzin.me"
          }
          env {
            # The names it gave downloads and the tablet's last file list, sent
            # by the tablet's Automate flow "Films to Movies and Stremio".
            name  = "DATA_DIR"
            value = "/app/data/download-row"
          }
          env_from {
            # AIOSTREAMS_UUID and AIOSTREAMS_PASSWORD.
            secret_ref { name = "aiostreams-probe-secrets" }
          }
          env_from {
            secret_ref { name = kubernetes_secret.download_row.metadata[0].name }
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8082
            }
            period_seconds = 30
          }
          volume_mount {
            name       = "download-row-script"
            mount_path = "/scripts"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }
          resources {
            requests = {
              cpu    = "5m"
              memory = "24Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }
        container {
          # "P2P via Sofia": the shared account's torrent rows as HTTPS rows. It
          # asks AIOStreams (variant "p2p" of Viktor's config, which keeps only
          # torrent rows) and relays the video from the Sofia streaming server
          # (stacks/stremio), so no London device torrents (Viktor 2026-11-23;
          # the London ISP objects to BitTorrent). Standard library only.
          # Tests: cd files && python3 -m unittest test_p2p_row
          name    = "p2p-row"
          image   = "docker.io/library/python:3.15.3-alpine"
          command = ["python3", "-u", "/scripts/p2p_row.py"]
          port {
            container_port = 8083
          }
          env {
            name  = "PORT"
            value = "8083"
          }
          env {
            # Variant "p2p" of Viktor's AIOStreams config (user config, not
            # Terraform): Torrentio P2P and Comet/StremThru P2P on, only the p2p
            # stream type kept, Real-Debrid's blocked-names list off.
            name  = "AIOSTREAMS_VARIANT"
            value = "p2p"
          }
          env {
            name  = "PUBLIC_URL"
            value = "https://aiostreams-p2p.viktorbarzin.me"
          }
          env {
            # The stremio Service (port 80 to its nginx). No login: its NetworkPolicy admits this namespace.
            name  = "STREMIO_BASE"
            value = "http://stremio.stremio.svc.cluster.local"
          }
          env_from {
            # AIOSTREAMS_UUID and AIOSTREAMS_PASSWORD.
            secret_ref { name = "aiostreams-probe-secrets" }
          }
          env_from {
            secret_ref { name = kubernetes_secret.p2p_row.metadata[0].name }
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8083
            }
            period_seconds = 30
          }
          volume_mount {
            name       = "p2p-row-script"
            mount_path = "/scripts"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "24Mi"
            }
            limits = {
              memory = "96Mi"
            }
          }
        }
        container {
          # Catalog rows with marks: the shared account's movie and series rows
          # come through here, and a title with no Real-Debrid row and no seeded
          # torrent gets a dimmed "NO SOURCES" poster (Viktor 2026-12-20; spec
          # specs/002-stremio-unwatchable-marks). It checks one title every 8 s
          # against AIOStreams on localhost (main config, then variant "p2p")
          # and scrapes public UDP trackers for torrents without peer counts.
          # Pillow draws the posters, so it is installed at start.
          # Tests: cd files && python3 -m unittest test_catalog_marks
          name    = "catalog-marks"
          image   = "docker.io/library/python:3.15.3-alpine"
          command = ["sh", "-c", "pip install --quiet --no-cache-dir --disable-pip-version-check --target /tmp/py pillow==13.0.0 && exec python3 -u /scripts/catalog_marks.py"]
          port {
            container_port = 8084
          }
          env {
            name  = "PORT"
            value = "8084"
          }
          env {
            name  = "PYTHONPATH"
            value = "/tmp/py"
          }
          env {
            name  = "PUBLIC_URL"
            value = "https://aiostreams-marks.viktorbarzin.me"
          }
          env {
            # Check results (marks.json) and the rendered posters.
            name  = "DATA_DIR"
            value = "/app/data/catalog-marks"
          }
          env_from {
            # AIOSTREAMS_UUID and AIOSTREAMS_PASSWORD.
            secret_ref { name = "aiostreams-probe-secrets" }
          }
          env_from {
            secret_ref { name = kubernetes_secret.catalog_marks.metadata[0].name }
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8084
            }
            period_seconds = 30
          }
          volume_mount {
            name       = "catalog-marks-script"
            mount_path = "/scripts"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "48Mi"
            }
            limits = {
              memory = "192Mi"
            }
          }
        }
        container {
          # Alerts StremioTorrentRowsOnAccount when any addon on the shared
          # Stremio account returns a raw torrent row: London devices would then
          # torrent on the flat's line. Torrent rows reach the account only
          # through "P2P via Sofia" (container p2p-row). Reads the addon list
          # with a saved session key, so it never signs in. The script is read
          # from the ConfigMap at each run, so a script change needs no restart.
          # Tests: cd files && python3 -m unittest test_torrent_row_guard
          name    = module.loop.container_name
          image   = "docker.io/library/python:3.15.3-alpine"
          command = module.loop.command
          port {
            name           = module.loop.port.name
            container_port = module.loop.port.number
          }
          env {
            name = "STREMIO_AUTH_KEY"
            value_from {
              secret_key_ref {
                name = "aiostreams-probe-secrets"
                key  = "STREMIO_AUTH_KEY"
              }
            }
          }
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
            read_only  = true
          }
          volume_mount {
            name       = "torrent-row-guard-script"
            mount_path = "/scripts"
            read_only  = true
          }
          resources {
            requests = { memory = "48Mi", cpu = "10m" }
            limits   = { memory = "96Mi" }
          }
        }
        volume {
          name = module.loop.volume
          empty_dir {}
        }
        volume {
          name = "torrent-row-guard-script"
          config_map {
            name = kubernetes_config_map.torrent_row_guard.metadata[0].name
          }
        }
        volume {
          name = "download-row-script"
          config_map {
            name = kubernetes_config_map.download_row.metadata[0].name
          }
        }
        volume {
          name = "catalog-marks-script"
          config_map {
            name = kubernetes_config_map.catalog_marks.metadata[0].name
          }
        }
        volume {
          name = "p2p-row-script"
          config_map {
            name = kubernetes_config_map.p2p_row.metadata[0].name
          }
        }
        volume {
          name = "rd-blocked-names-script"
          config_map {
            name = kubernetes_config_map.rd_blocked_names.metadata[0].name
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_data.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
  depends_on = [kubernetes_manifest.auth_secret, kubernetes_manifest.probe_secrets]
}

# AIOStreams accounts: the built-in proxy's, and viktor's admin login for the
# dashboard (Vault secret/viktor aiostreams_admin_password). AIOStreams reads
# AIOSTREAMS_AUTH only at start, so changing a Vault key needs a rollout.
resource "kubernetes_manifest" "auth_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "aiostreams-auth"
      namespace = kubernetes_namespace.aiostreams.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "aiostreams-auth"
        template = {
          data = {
            # viktor is unlisted in AIOSTREAMS_AUTH_PERMISSIONS, so admin: the
            # dashboard at /dashboard, which shows each proxied stream and its
            # bandwidth (added 2026-11-12 to judge the London proxy trial).
            AIOSTREAMS_AUTH = "proxy:{{ .proxy_password }},viktor:{{ .admin_password }}"
          }
        }
      }
      data = [
        { secretKey = "proxy_password", remoteRef = { key = "viktor", property = "aiostreams_proxy_password" } },
        { secretKey = "admin_password", remoteRef = { key = "viktor", property = "aiostreams_admin_password" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.aiostreams]
}

resource "kubernetes_service" "aiostreams" {
  metadata {
    name      = "aiostreams"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
    labels = {
      "app" = "aiostreams"
    }
  }

  spec {
    selector = {
      app = "aiostreams"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 3000
    }
  }
}

resource "kubernetes_manifest" "probe_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "aiostreams-probe-secrets"
      namespace = kubernetes_namespace.aiostreams.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = { name = "aiostreams-probe-secrets" }
      data = [
        { secretKey = "AIOSTREAMS_UUID", remoteRef = { key = "viktor", property = "aiostreams_uuid" } },
        { secretKey = "AIOSTREAMS_PASSWORD", remoteRef = { key = "viktor", property = "aiostreams_password" } },
        { secretKey = "STREMIO_EMAIL", remoteRef = { key = "viktor", property = "stremio_email" } },
        { secretKey = "STREMIO_PASSWORD", remoteRef = { key = "viktor", property = "stremio_password" } },
        # A Stremio session key for the shared account, made by one sign-in on
        # 2026-11-23, so stremio-torrent-guard never signs in.
        { secretKey = "STREMIO_AUTH_KEY", remoteRef = { key = "viktor", property = "stremio_guard_authkey" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.aiostreams]
}

# /app/data holds only regenerable files since the database moved to the
# shared Postgres: the anime database with its ETag sidecars, ID and scene
# mappings, templates, cache/ and the instance-id file that lets a restarted
# pod reclaim its own stream sessions. No embedded DB, so NFS is safe, and it
# keeps those files across restarts without using a proxmox-csi hotplug slot.
# Moved off aiostreams-data-proxmox on 2026-11-09
# (docs/research/2026-11-09-block-volume-db-consolidation.md).
module "nfs_data" {
  source             = "../../../modules/kubernetes/nfs_volume"
  name               = "aiostreams-data-host"
  namespace          = kubernetes_namespace.aiostreams.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/aiostreams"
  storage            = "5Gi"
  storage_class_name = "nfs-pve"
}

module "nfs_backup" {
  source             = "../../../modules/kubernetes/nfs_volume"
  name               = "aiostreams-backup"
  namespace          = kubernetes_namespace.aiostreams.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/aiostreams-backup"
  storage            = "1Gi"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_cron_job_v1" "config_backup" {
  metadata {
    name      = "aiostreams-config-backup"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "sunday" means every night that is a Sunday (UTC).
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "sunday"
    }
  }
  spec {
    schedule = "0 3 * * 0" # Sunday 03:00 weekly
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 2
        ttl_seconds_after_finished = 600
        template {
          metadata {}
          spec {
            priority_class_name = var.restart_group.class
            restart_policy      = "Never"
            container {
              name  = "backup"
              image = "docker.io/library/python:3.15-alpine"
              command = ["/bin/sh", "-c", <<-EOT
                pip install --quiet --disable-pip-version-check requests && python3 -c '
import requests, os, time, json, sys, datetime, glob

BASE = "http://aiostreams.aiostreams.svc.cluster.local"
PUSHGATEWAY = "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/aiostreams-config-backup"
UUID = os.environ["AIOSTREAMS_UUID"]
PW = os.environ["AIOSTREAMS_PASSWORD"]
BACKUP_DIR = "/backup"
RETENTION_DAYS = 90

success = 0
bytes_written = 0
start = time.time()

try:
    # Since v2.35 the user API takes Basic auth and answers 400 to query params,
    # which had failed this backup every week from 2026-10-11.
    r = requests.get(f"{BASE}/api/v1/user/", params={"raw": "true"}, auth=(UUID, PW), timeout=30)
    r.raise_for_status()
    data = r.json()["data"]["userData"]
    if not data:
        raise RuntimeError("empty userData from API")

    os.makedirs(BACKUP_DIR, exist_ok=True)
    ts = datetime.datetime.utcnow().strftime("%Y-%m-%d_%H%M")
    path = f"{BACKUP_DIR}/config-{ts}.json"
    with open(path, "w") as f:
        json.dump(data, f, indent=2, sort_keys=True)
    bytes_written = os.path.getsize(path)
    os.chmod(path, 0o600)
    print(f"OK wrote {path} ({bytes_written} bytes)")

    # Prune backups older than RETENTION_DAYS
    cutoff = time.time() - (RETENTION_DAYS * 86400)
    pruned = 0
    for f in glob.glob(f"{BACKUP_DIR}/config-*.json"):
        if os.path.getmtime(f) < cutoff:
            os.unlink(f)
            pruned += 1
    if pruned:
        print(f"Pruned {pruned} old backups")
    success = 1
except Exception as e:
    print(f"ERROR: {e}", file=sys.stderr)

duration = time.time() - start
body = (
    "# TYPE aiostreams_config_backup_success gauge\n"
    f"aiostreams_config_backup_success {success}\n"
    "# TYPE aiostreams_config_backup_bytes gauge\n"
    f"aiostreams_config_backup_bytes {bytes_written}\n"
    "# TYPE aiostreams_config_backup_duration_seconds gauge\n"
    f"aiostreams_config_backup_duration_seconds {duration:.3f}\n"
    "# TYPE aiostreams_config_backup_last_run_timestamp gauge\n"
    f"aiostreams_config_backup_last_run_timestamp {int(time.time())}\n"
)
try:
    requests.post(PUSHGATEWAY, data=body, timeout=10).raise_for_status()
except Exception as e:
    print(f"WARN: pushgateway POST failed: {e}", file=sys.stderr)

sys.exit(0 if success else 1)
'
              EOT
              ]
              env_from {
                secret_ref { name = "aiostreams-probe-secrets" }
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
              resources {
                requests = { memory = "64Mi", cpu = "10m" }
                limits   = { memory = "128Mi" }
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_backup.claim_name
              }
            }
          }
        }
      }
    }
  }
  depends_on = [kubernetes_manifest.probe_secrets, kubernetes_deployment.aiostreams, module.nfs_backup]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

resource "kubernetes_config_map" "torrent_row_guard" {
  metadata {
    name      = "torrent-row-guard"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
  }
  data = {
    "torrent_row_guard.py" = file("${path.module}/files/torrent_row_guard.py")
  }
}

# The pod's Loop: periodic tasks run by supercronic in the "loop" container
# instead of a CronJob pod per run (ADR-0069). LoopTaskFailing and LoopDown
# watch it; StremioTorrentRowsOnAccount reads what the task pushes.
module "loop" {
  source = "../../../modules/kubernetes/loop"
  tasks = {
    stremio-torrent-guard = {
      schedule = "17 * * * *"
      command  = "python3 -u /scripts/torrent_row_guard.py"
    }
  }
}

resource "kubernetes_cron_job_v1" "stremio_account_backup" {
  metadata {
    name      = "stremio-account-backup"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "sunday" means every night that is a Sunday (UTC).
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "sunday"
    }
  }
  spec {
    schedule = "0 4 * * 0" # Sunday 04:00 weekly (1h after config-backup)
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 2
        ttl_seconds_after_finished = 600
        template {
          metadata {}
          spec {
            priority_class_name = var.restart_group.class
            restart_policy      = "Never"
            container {
              name  = "backup"
              image = "docker.io/library/python:3.15-alpine"
              command = ["/bin/sh", "-c", <<-EOT
                pip install --quiet --disable-pip-version-check requests && python3 -c '
import requests, os, time, json, sys, datetime, glob

BASE = "https://api.strem.io/api"
PUSHGATEWAY = "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/stremio-account-backup"
EMAIL = os.environ["STREMIO_EMAIL"]
PASSWORD = os.environ["STREMIO_PASSWORD"]
BACKUP_DIR = "/backup"
RETENTION_DAYS = 90

success = 0
bytes_written = 0
addon_count = 0
start = time.time()

try:
    r = requests.post(f"{BASE}/login", json={"type":"Login","email":EMAIL,"password":PASSWORD}, timeout=20)
    r.raise_for_status()
    auth = r.json()["result"]["authKey"]

    r2 = requests.post(f"{BASE}/addonCollectionGet", json={"type":"AddonCollectionGet","authKey":auth,"update":True}, timeout=30)
    r2.raise_for_status()
    addons = r2.json()["result"]["addons"]
    addon_count = len(addons)

    os.makedirs(BACKUP_DIR, exist_ok=True)
    ts = datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%d_%H%M")
    path = f"{BACKUP_DIR}/stremio-collection-{ts}.json"
    payload = {"capturedAt": ts, "email": EMAIL, "addonCount": addon_count, "addons": addons}
    with open(path, "w") as f:
        json.dump(payload, f, indent=2, sort_keys=True)
    bytes_written = os.path.getsize(path)
    os.chmod(path, 0o600)
    print(f"OK wrote {path} ({bytes_written} bytes, {addon_count} addons)")

    # Logout to invalidate the auth key
    try:
        requests.post(f"{BASE}/logout", json={"type":"Logout","authKey":auth}, timeout=10)
    except Exception:
        pass

    # Prune older than RETENTION_DAYS
    cutoff = time.time() - (RETENTION_DAYS * 86400)
    pruned = 0
    for f in glob.glob(f"{BACKUP_DIR}/stremio-collection-*.json"):
        if os.path.getmtime(f) < cutoff:
            os.unlink(f); pruned += 1
    if pruned: print(f"Pruned {pruned} old backups")
    success = 1
except Exception as e:
    print(f"ERROR: {e}", file=sys.stderr)

duration = time.time() - start
body = (
    "# TYPE stremio_account_backup_success gauge\n"
    f"stremio_account_backup_success {success}\n"
    "# TYPE stremio_account_backup_bytes gauge\n"
    f"stremio_account_backup_bytes {bytes_written}\n"
    "# TYPE stremio_account_backup_addon_count gauge\n"
    f"stremio_account_backup_addon_count {addon_count}\n"
    "# TYPE stremio_account_backup_duration_seconds gauge\n"
    f"stremio_account_backup_duration_seconds {duration:.3f}\n"
    "# TYPE stremio_account_backup_last_run_timestamp gauge\n"
    f"stremio_account_backup_last_run_timestamp {int(time.time())}\n"
)
try:
    requests.post(PUSHGATEWAY, data=body, timeout=10).raise_for_status()
except Exception as e:
    print(f"WARN: pushgateway POST failed: {e}", file=sys.stderr)

sys.exit(0 if success else 1)
'
              EOT
              ]
              env_from {
                secret_ref { name = "aiostreams-probe-secrets" }
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
              resources {
                requests = { memory = "64Mi", cpu = "10m" }
                limits   = { memory = "128Mi" }
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_backup.claim_name
              }
            }
          }
        }
      }
    }
  }
  depends_on = [kubernetes_manifest.probe_secrets, module.nfs_backup]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

module "ingress" {
  source = "../../../modules/kubernetes/ingress_factory"
  # auth = "app": AIOStreams enforces its own UUID + password gate on /configure
  # and /api/*, and Stremio addon URLs (/stremio/{uuid}/{encryptedPassword}/...)
  # use the encryptedPassword path segment as a bearer token. Authentik forward-auth
  # broke Stremio clients (cannot follow OAuth 302) and is redundant with the app's
  # own auth. UUIDs are 128-bit random; password attempts are rate-limited.
  auth            = "app"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.aiostreams.metadata[0].name
  name            = "aiostreams"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "AIOStreams"
    "gethomepage.dev/description"  = "Streaming addon manager"
    "gethomepage.dev/icon"         = "stremio.png"
    "gethomepage.dev/group"        = "Media & Entertainment"
    "gethomepage.dev/pod-selector" = ""
  }
}

# Grey-cloud name for the same app, carrying the built-in proxy's video.
# Real-Debrid allows one public IP at a time; Viktor's config proxies its RD
# streams through here so London playback reaches RD from the Sofia IP, the
# same IP emo's TV uses (emo installs /v/sofia,bg-rows; sofia plays
# direct). Proxy URLs carry SECRET_KEY-encrypted credentials checked on every
# request. CrowdSec covers the origin in nftables, as for stremio.
module "ingress_direct" {
  source = "../../../modules/kubernetes/ingress_factory"
  # auth = "app": the same AIOStreams app as module.ingress, with the same own
  # UUID + password gate; proxy URLs also carry encrypted proxy credentials.
  auth         = "app"
  dns_type     = "non-proxied" # video: Cloudflare's CDN terms bar it on proxied hosts
  namespace    = kubernetes_namespace.aiostreams.metadata[0].name
  name         = "aiostreams-direct"
  service_name = kubernetes_service.aiostreams.metadata[0].name
  # No Turnstile gate: Stremio players fetching video.
  turnstile        = false
  homepage_enabled = false
  tls_secret_name  = var.tls_secret_name
}

resource "kubernetes_service" "download_row" {
  metadata {
    name      = "aiostreams-download"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
    labels = {
      "app" = "aiostreams"
    }
  }
  spec {
    selector = {
      app = "aiostreams"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8082
    }
  }
}

# The download-row addon (container download-row above). It serves only JSON;
# the files themselves come from aiostreams-direct, so this host can sit
# behind Cloudflare.
module "ingress_download" {
  source = "../../../modules/kubernetes/ingress_factory"
  # auth = "app": the path token is the gate (see random_id.download_row_token).
  # Stremio clients cannot follow a sign-in redirect.
  auth             = "app"
  dns_type         = "proxied"
  namespace        = kubernetes_namespace.aiostreams.metadata[0].name
  name             = "aiostreams-download"
  service_name     = kubernetes_service.download_row.metadata[0].name
  turnstile        = false # Stremio clients, not browsers
  homepage_enabled = false
  tls_secret_name  = var.tls_secret_name
}

resource "kubernetes_service" "p2p_row" {
  metadata {
    name      = "aiostreams-p2p"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
    labels = {
      "app" = "aiostreams"
    }
  }
  spec {
    selector = {
      app = "aiostreams"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8083
    }
  }
}

# The P2P via Sofia addon (container p2p-row above). Video crosses this host.
module "ingress_p2p" {
  source = "../../../modules/kubernetes/ingress_factory"
  # auth = "app": the path token is the gate (see random_id.p2p_row_token).
  # Stremio clients cannot follow a sign-in redirect.
  auth             = "app"
  dns_type         = "non-proxied" # video: Cloudflare's CDN terms bar it on proxied hosts
  namespace        = kubernetes_namespace.aiostreams.metadata[0].name
  name             = "aiostreams-p2p"
  service_name     = kubernetes_service.p2p_row.metadata[0].name
  turnstile        = false # Stremio players, not browsers
  homepage_enabled = false
  tls_secret_name  = var.tls_secret_name
}


resource "kubernetes_service" "catalog_marks" {
  metadata {
    name      = "aiostreams-marks"
    namespace = kubernetes_namespace.aiostreams.metadata[0].name
    labels = {
      "app" = "aiostreams"
    }
  }
  spec {
    selector = {
      app = "aiostreams"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8084
    }
  }
}

# The catalog-marks addon (container catalog-marks above). JSON and posters
# only, no video, so this host can sit behind Cloudflare.
module "ingress_marks" {
  source = "../../../modules/kubernetes/ingress_factory"
  # auth = "app": the path token is the gate (see random_id.catalog_marks_token).
  # Stremio clients cannot follow a sign-in redirect.
  auth             = "app"
  dns_type         = "proxied"
  namespace        = kubernetes_namespace.aiostreams.metadata[0].name
  name             = "aiostreams-marks"
  service_name     = kubernetes_service.catalog_marks.metadata[0].name
  turnstile        = false # Stremio clients, not browsers
  homepage_enabled = false
  tls_secret_name  = var.tls_secret_name
}
