# The TypeScript Roles, dark (tv repo docs/design/2026-12-05-port-map/plan.md,
# unit X3; Viktor approved it on 2026-12-07).
#
# Five Deployments beside the Python ones, one replica each, from the image
# the tv repo's server/Dockerfile builds (ghcr.io/viktorbarzin/tv-server):
#
#   tv-gateway        website, API contract, sign-in, notices
#   tv-relay          the video path: /proxy, /relay, Feed paths, peer reads
#   tv-control        the jobs: extraction, Watcher, replays, Media Jobs
#   tv-transcoder-ts  live ladders on the GPU
#   tv-recorder-ts    recordings under /data/recordings
#
# ROUTES. Since the cut-over (plan step 6, 2026-12-07) the API contract's
# prefix /tv.v1. reaches tv-gateway through ingress_tv_contract, and the
# video path reaches tv-relay through tv_video_routes. Since 2026-12-08 the
# website (web/, React) reaches tv-gateway through tv_site_routes, and the
# update check, sign-in, /admin/login, /pair and the reports webhook through
# tv_gateway_plain_routes and the carve-outs (end of this file). Every other
# public path, the Legacy API above all, reaches the main ingress, which
# sends it to tv-gateway while python_edge is false (below) and to the Python
# Edges through the `tv` Service while it is true. The Services here select app=tv-ts, and the
# public `tv` Service, tv-edge-peers, tv-transcoder, tv-worker and the
# tv-edge PDB all select app=tv.
#
# WHY app=tv-ts AND NOT app=tv. Two things select on app=tv and must not
# see these pods:
#   - the tv repo's .woodpecker/deploy.yml rolls every Deployment labelled
#     app=tv to the Python image it just built;
#   - the Python Services above.
# Prometheus job `tv` (stacks/monitoring) scrapes both app=tv and app=tv-ts
# since the cut-over, labelled by role. The Gateway's
# tv_client_build_last_request_timestamp_seconds is what the tv repo's
# Traffic gate reads.
# The container is still named `tv`, so the logs land in Loki as tv/tv like
# the Python ones. The Loki rule on "[library] ladder failed" counts both.
#
# ONLY THESE ROLES RUN JOBS since the cut-over (2026-12-07, stage B). The
# Python Worker, Watcher, Transcoder and Recorder run no pod (replicas 0 in
# main.tf, watcher.tf and recorder.tf), and the two Python Edges are
# serve-only (TV_SERVE_ONLY): they answer the Legacy API, the site and the
# video paths still listed as Python in tv_video_routes, and run no job of
# their own. tv-control files Watcher and source probe issues on
# viktor/infra, as the Python Watcher and Worker did. Shared state is
# shared on purpose: the Transcoders' session registry in Redis
# (tv:v1:tc:*) let the last Python Transcoder hand its sessions over, and
# Control adopts Python-started Media Jobs by label (plan risk C7).
#
# The Roles reach each other through their own Services (roles.md Q4):
# every base URL that points at the `tv` Service on the Python side points
# at tv-relay here, and the Relays find each other through tv-relay-peers
# (roles.md Q8), apart from the Python Edges' ring.
#
# Terraform owns the image tag (ts_image_tag), unlike the Python
# Deployments, whose tag the tv deploy pipeline sets.

variable "ts_image_tag" {
  type    = string
  default = "c5674be2"
  validation {
    condition     = can(regex("^[0-9a-f]{8,40}$", var.ts_image_tag))
    error_message = "ts_image_tag must be a tv commit whose tv-server image is on ghcr (8 to 40 hex characters)."
  }
}

locals {
  ts_image = "ghcr.io/viktorbarzin/tv-server:${var.ts_image_tag}"

  ts_labels = {
    gateway    = { app = "tv-ts", role = "gateway" }
    relay      = { app = "tv-ts", role = "relay" }
    control    = { app = "tv-ts", role = "control" }
    transcoder = { app = "tv-ts", role = "transcoder" }
    recorder   = { app = "tv-ts", role = "recorder" }
  }

  ts_gateway_url    = "http://tv-gateway.${local.tv_namespace}.svc.cluster.local"
  ts_relay_url      = "http://tv-relay.${local.tv_namespace}.svc.cluster.local"
  ts_control_url    = "http://tv-control.${local.tv_namespace}.svc.cluster.local"
  ts_transcoder_url = "http://tv-transcoder-ts.${local.tv_namespace}.svc.cluster.local"

  # One shape for every env entry, so the lists below concatenate and one
  # dynamic block writes them: a literal `value`, a Secret key, or a pod
  # field. Kept as ORDERED LISTS, as tv_env_values in main.tf.
  ts_pod_env = [
    { name = "POD_IP", value = null, secret = null, key = null, optional = null, field = "status.podIP" },
    { name = "POD_NAME", value = null, secret = null, key = null, optional = null, field = "metadata.name" },
  ]
  # What every Role needs: Redis, Postgres, the pinned keys and the
  # ingress proof (set on every Role; see the Edge in main.tf).
  ts_core_env = [
    { name = "SHARE_REGISTRY_REDIS_URL", value = null, secret = "tv-redis", key = "SHARE_REGISTRY_REDIS_URL", optional = false, field = null },
    { name = "CHANNELS_REDIS_URL", value = null, secret = "tv-redis", key = "CHANNELS_REDIS_URL", optional = false, field = null },
    { name = "ADMIN_SESSION_KEY", value = null, secret = "tv-secrets", key = "admin_session_key", optional = false, field = null },
    { name = "URL_SIGNING_KEY", value = null, secret = "tv-secrets", key = "url_signing_key", optional = false, field = null },
    { name = "FEED_ID_KEY", value = null, secret = "tv-secrets", key = "feed_id_key", optional = false, field = null },
    { name = "PLAYBACK_REPORT_KEY", value = null, secret = "tv-secrets", key = "playback_report_key", optional = false, field = null },
    { name = "INGRESS_PROOF_SECRET", value = null, secret = kubernetes_secret.ingress_proof.metadata[0].name, key = "proof", optional = false, field = null },
    { name = "VIEWING_DATABASE_URL", value = "postgresql://tv@${var.postgresql_host}:5432/tv", secret = null, key = null, optional = null, field = null },
    { name = "VIEWING_DATABASE_PASSWORD_FILE", value = "/secrets/viewing-db/password", secret = null, key = null, optional = null, field = null },
    { name = "TV_SLACK_WEBHOOK", value = null, secret = "tv-guard-secrets", key = "slack_webhook", optional = true, field = null },
  ]
  # The Edge and Worker's shared env (main.tf), for the three Roles that
  # split their work. A Role reads only the variables its config table
  # (server/packages/core/src/config.ts) gives it, so the rest are inert.
  ts_app_env = concat(
    [for e in local.tv_env_values : { name = e.name, value = e.value, secret = null, key = null, optional = null, field = null }],
    [for e in local.tv_env_secrets : { name = e.name, value = null, secret = e.secret, key = e.key, optional = e.optional, field = null }],
  )

  ts_env = {
    gateway = concat(local.ts_pod_env, [
      { name = "ROLE", value = "gateway", secret = null, key = null, optional = null, field = null },
      { name = "CONTROL_URL", value = local.ts_control_url, secret = null, key = null, optional = null, field = null },
      # Recording ladders (PlayRecording) start on the TypeScript Transcoder
      # and read their source through the Relay.
      { name = "TRANSCODER_URL", value = local.ts_transcoder_url, secret = null, key = null, optional = null, field = null },
      { name = "TRANSCODE_SOURCE_BASE", value = local.ts_relay_url, secret = null, key = null, optional = null, field = null },
      { name = "SHARE_THUMBNAIL_DIR", value = "/tmp/share-thumbs", secret = null, key = null, optional = null, field = null },
      { name = "RECORDINGS_CAP_GB", value = "150", secret = null, key = null, optional = null, field = null },
      { name = "SENTRY_BROWSER_DSN", value = null, secret = "tv-browser-telemetry", key = "dsn", optional = true, field = null },
      # /admin/login checks the proof tv-ingress-proof stamps (ingress-proof.tf),
      # as the Python Edge does. Without it the Gateway trusts any caller that
      # reaches its Service with X-authentik-* headers.
      { name = "INGRESS_PROOF_SECRET", value = null, secret = kubernetes_secret.ingress_proof.metadata[0].name, key = "proof", optional = false, field = null },
    ], local.ts_app_env),
    relay = concat(local.ts_pod_env, [
      { name = "ROLE", value = "relay", secret = null, key = null, optional = null, field = null },
      # Its own ring, apart from the Python Edges' (roles.md Q8).
      { name = "EDGE_PEERS_DNS", value = "tv-relay-peers.${local.tv_namespace}.svc.cluster.local", secret = null, key = null, optional = null, field = null },
      # The Edges' 768, not the code default (384): since the cut-over every
      # viewer's video goes through the Relays, Server preloads included.
      { name = "UPSTREAM_COPY_MAX_MB", value = "768", secret = null, key = null, optional = null, field = null },
      { name = "PRELOAD_EDGE_BASE", value = local.ts_relay_url, secret = null, key = null, optional = null, field = null },
      { name = "TRANSCODER_URL", value = local.ts_transcoder_url, secret = null, key = null, optional = null, field = null },
      { name = "TRANSCODE_SOURCE_BASE", value = local.ts_relay_url, secret = null, key = null, optional = null, field = null },
      { name = "CONTROL_URL", value = local.ts_control_url, secret = null, key = null, optional = null, field = null },
      { name = "RECORDINGS_DIR", value = "/data/recordings", secret = null, key = null, optional = null, field = null },
    ], local.ts_app_env),
    control = concat(local.ts_pod_env, [
      { name = "ROLE", value = "control", secret = null, key = null, optional = null, field = null },
      # The browser verifier plays through the Relay's /proxy (roles.md Q4).
      { name = "PLAYBACK_VERIFY_PROXY_BASE", value = local.ts_relay_url, secret = null, key = null, optional = null, field = null },
      # A Control that does not hold the lease forwards to the holder; this is
      # the Service the Gateway and Relay call (plan D2).
      { name = "CONTROL_URL", value = local.ts_control_url, secret = null, key = null, optional = null, field = null },
      # Replay ladders and Early copies as card Jobs, as on the Worker.
      { name = "TV_GPU_JOBS", value = "1", secret = null, key = null, optional = null, field = null },
      # The Watcher, as watcher.tf, reading through the Relay.
      { name = "WATCHER_EDGE_BASE", value = local.ts_relay_url, secret = null, key = null, optional = null, field = null },
      { name = "WATCHER_FULL_SLOTS", value = "10", secret = null, key = null, optional = null, field = null },
      { name = "WATCHER_DOWNLOAD_BUDGET_MBPS", value = "45", secret = null, key = null, optional = null, field = null },
      { name = "STGLEDAI_MAX_OPEN_FEEDS_PER_EXIT", value = "16", secret = null, key = null, optional = null, field = null },
      { name = "STGLEDAI_MAX_MINTS_PER_HOUR_PER_EXIT", value = "80", secret = null, key = null, optional = null, field = null },
      { name = "WATCHER_ISSUE_REPO", value = "viktor/infra", secret = null, key = null, optional = null, field = null },
      # Live since the cut-over (tv plan step 6, stage B, 2026-12-07): the Watcher files its
      # issues on viktor/infra and the daily source probe files its own, as
      # the Python Watcher and Worker did.
      { name = "SOURCE_PROBE_FILE", value = "1", secret = null, key = null, optional = null, field = null },
      { name = "WATCHER_SLACK_WEBHOOK", value = null, secret = "tv-guard-secrets", key = "slack_webhook", optional = true, field = null },
      { name = "WATCHER_FORGEJO_TOKEN", value = null, secret = "tv-guard-secrets", key = "forgejo_token", optional = true, field = null },
    ], local.ts_app_env),
    transcoder = concat(local.ts_pod_env, [
      { name = "ROLE", value = "transcoder", secret = null, key = null, optional = null, field = null },
      { name = "TRANSCODE_DIR", value = "/transcode", secret = null, key = null, optional = null, field = null },
      # The same caps as the Python Transcoder: admission counts the shared
      # session sets in Redis, so both pods must agree on the limits.
      { name = "TRANSCODE_MAX_SESSIONS", value = "2", secret = null, key = null, optional = null, field = null },
      { name = "TRANSCODE_LIVE_HDR", value = "1", secret = null, key = null, optional = null, field = null },
      { name = "CHANNEL_DEINTERLACE_MAX_SESSIONS", value = "4", secret = null, key = null, optional = null, field = null },
      { name = "CHANNEL_DEINTERLACE_DIR", value = "/deinterlace", secret = null, key = null, optional = null, field = null },
      { name = "WARM_ENCODER_PROXY_BASE", value = local.ts_relay_url, secret = null, key = null, optional = null, field = null },
    ], local.ts_core_env),
    recorder = concat(local.ts_pod_env, [
      { name = "ROLE", value = "recorder", secret = null, key = null, optional = null, field = null },
      { name = "RECORDER_EDGE_BASE", value = local.ts_relay_url, secret = null, key = null, optional = null, field = null },
      { name = "GATEWAY_URL", value = local.ts_gateway_url, secret = null, key = null, optional = null, field = null },
      { name = "RECORDINGS_DIR", value = "/data/recordings", secret = null, key = null, optional = null, field = null },
      { name = "RECORDINGS_CAP_GB", value = "150", secret = null, key = null, optional = null, field = null },
    ], local.ts_core_env),
  }

  # Limits keep the Python ones' headroom where the work is the same
  # (Control runs the Worker's jobs, the Transcoder the same encoders and
  # memory-backed scratch). The Relay carries every viewer's video since the
  # cut-over, so it is sized as the Edges were (main.tf): a 768 MiB copy plus
  # about 1.1 GiB of process, which OOM-killed the Edges at 2Gi.
  ts_resources = {
    gateway    = { cpu = "50m", memory = "256Mi", limit = "1Gi" }
    relay      = { cpu = "100m", memory = "1Gi", limit = "3Gi" }
    control    = { cpu = "50m", memory = "384Mi", limit = "1536Mi" }
    transcoder = { cpu = "100m", memory = "256Mi", limit = "2560Mi" }
    recorder   = { cpu = "50m", memory = "192Mi", limit = "512Mi" }
  }

  # Bun stops in 45 s (STOP_SECONDS, server/packages/core/src/role.ts), then
  # finishes its flushes. Each grace period is the preStop plus that plus a
  # margin: 10 + 45 + 15 on the Gateway and Relay, 5 + 45 + 15 on Control,
  # 20 + 45 + 10 on the Recorder, and on the Transcoder the handover's 75 s
  # deadline plus its 5 s connect allowance, then 45 + 10.
  ts_stop = {
    gateway    = { grace = 70, pre_stop = ["/bin/sh", "-c", "kill -USR1 1; sleep 10"] }
    relay      = { grace = 70, pre_stop = ["/bin/sh", "-c", "kill -USR1 1; sleep 10"] }
    control    = { grace = 65, pre_stop = ["/bin/sh", "-c", "kill -USR1 1; sleep 5"] }
    transcoder = { grace = 135, pre_stop = ["bun", "roles/transcoder/src/handover-cli.ts", "--deadline", "75"] }
    # As the Python Recorder: the old pod keeps recording until the new one
    # has caught up; both write the same segments and the index keeps one.
    recorder = { grace = 75, pre_stop = ["sleep", "20"] }
  }

  # /data and the replay cache per Role. Only Control writes them (it
  # replaces the Worker), and only the Recorder writes recordings/.
  ts_mounts = {
    gateway    = [{ volume = "data", path = "/data", sub_path = null, read_only = true }, { volume = "viewing-db", path = "/secrets/viewing-db", sub_path = null, read_only = true }]
    relay      = [{ volume = "data", path = "/data", sub_path = null, read_only = true }, { volume = "replay-cache", path = "/replay-cache", sub_path = null, read_only = true }, { volume = "viewing-db", path = "/secrets/viewing-db", sub_path = null, read_only = true }]
    control    = [{ volume = "data", path = "/data", sub_path = null, read_only = false }, { volume = "replay-cache", path = "/replay-cache", sub_path = null, read_only = false }, { volume = "viewing-db", path = "/secrets/viewing-db", sub_path = null, read_only = true }]
    transcoder = [{ volume = "transcode", path = "/transcode", sub_path = null, read_only = false }, { volume = "deinterlace", path = "/deinterlace", sub_path = null, read_only = false }, { volume = "viewing-db", path = "/secrets/viewing-db", sub_path = null, read_only = true }]
    recorder   = [{ volume = "data", path = "/data/recordings", sub_path = "recordings", read_only = false }, { volume = "viewing-db", path = "/secrets/viewing-db", sub_path = null, read_only = true }]
  }

  # Two Relays, as there were two Edges: one keeps serving while the other
  # rolls, drains or is OOM-killed, and they share reads through the peer
  # ring (tv-relay-peers).
  ts_roles = {
    gateway = { name = "tv-gateway", account = null, strategy = "RollingUpdate", gpu = false, replicas = 1 }
    relay   = { name = "tv-relay", account = "tv-relay", strategy = "RollingUpdate", gpu = false, replicas = 2 }
    control = { name = "tv-control", account = "tv-control", strategy = "RollingUpdate", gpu = false, replicas = 1 }
    # Recreate: a second pod would need a second gpumem seat.
    transcoder = { name = "tv-transcoder-ts", account = null, strategy = "Recreate", gpu = true, replicas = 1 }
    recorder   = { name = "tv-recorder-ts", account = null, strategy = "RollingUpdate", gpu = false, replicas = 1 }
  }
}

resource "kubernetes_deployment_v1" "tv_ts" {
  for_each = local.ts_roles
  depends_on = [
    kubernetes_manifest.redis_external_secret,
    kubernetes_service_account_v1.tv_relay,
    kubernetes_service_account_v1.tv_control,
  ]
  metadata {
    name      = each.value.name
    namespace = local.tv_namespace
    labels    = merge(local.ts_labels[each.key], { tier = local.tiers.aux })
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = each.value.replicas
    strategy {
      type = each.value.strategy
      dynamic "rolling_update" {
        for_each = each.value.strategy == "RollingUpdate" ? [1] : []
        content {
          max_surge       = "1"
          max_unavailable = "0"
        }
      }
    }
    selector {
      match_labels = local.ts_labels[each.key]
    }
    template {
      metadata {
        labels = local.ts_labels[each.key]
      }
      spec {
        termination_grace_period_seconds = local.ts_stop[each.key].grace
        service_account_name             = each.value.account
        automount_service_account_token  = each.value.account != null
        # k8s-node1 carries nvidia.com/gpu=true:NoSchedule. No
        # android-emulator-yields-to label and no gpu-workload-first class:
        # this pod never sleeps the emulator, and a Python Transcoder surge
        # pod outranks it.
        dynamic "toleration" {
          for_each = each.value.gpu ? [1] : []
          content {
            key      = "nvidia.com/gpu"
            operator = "Equal"
            value    = "true"
            effect   = "NoSchedule"
          }
        }
        container {
          name    = "tv"
          image   = local.ts_image
          command = ["bun", "roles/${each.key}/src/main.ts"]
          port {
            container_port = 8000
          }
          resources {
            requests = {
              cpu    = local.ts_resources[each.key].cpu
              memory = local.ts_resources[each.key].memory
            }
            # One GPU slice and a 1000 gpumem seat, not the Python
            # Transcoder's 2400: node1 had 2,700 free on 2026-12-07, and
            # 1000 leaves room for a Python Transcoder surge pod (2400) once
            # the emulator (800) sleeps. Enough for the sessions a dark pod
            # gets; the seat only reserves (see main.tf).
            limits = merge(
              { memory = local.ts_resources[each.key].limit },
              each.value.gpu ? { "nvidia.com/gpu" = "1", "viktorbarzin.me/gpumem" = "1000" } : {},
            )
          }
          # Ready per Role (server/packages/core/src/readiness.ts). No route
          # reads it; it tells a rollout the pod came up. No liveness probe,
          # as on the Python Roles.
          readiness_probe {
            http_get {
              path = "/health/ready"
              port = 8000
            }
            initial_delay_seconds = 5
            period_seconds        = 5
            timeout_seconds       = 3
            failure_threshold     = 24
          }
          lifecycle {
            pre_stop {
              exec {
                command = local.ts_stop[each.key].pre_stop
              }
            }
          }
          dynamic "env" {
            for_each = local.ts_env[each.key]
            content {
              name  = env.value.name
              value = env.value.value
              dynamic "value_from" {
                for_each = env.value.value == null ? [env.value] : []
                content {
                  dynamic "secret_key_ref" {
                    for_each = value_from.value.secret != null ? [value_from.value] : []
                    content {
                      name     = secret_key_ref.value.secret
                      key      = secret_key_ref.value.key
                      optional = secret_key_ref.value.optional
                    }
                  }
                  dynamic "field_ref" {
                    for_each = value_from.value.field != null ? [value_from.value] : []
                    content {
                      field_path = field_ref.value.field
                    }
                  }
                }
              }
            }
          }
          dynamic "volume_mount" {
            for_each = local.ts_mounts[each.key]
            content {
              name       = volume_mount.value.volume
              mount_path = volume_mount.value.path
              sub_path   = volume_mount.value.sub_path
              read_only  = volume_mount.value.read_only
            }
          }
        }
        dynamic "volume" {
          for_each = contains([for m in local.ts_mounts[each.key] : m.volume], "data") ? [1] : []
          content {
            name = "data"
            persistent_volume_claim {
              claim_name = module.nfs_data.claim_name
              read_only  = each.key == "gateway" || each.key == "relay"
            }
          }
        }
        dynamic "volume" {
          for_each = contains([for m in local.ts_mounts[each.key] : m.volume], "replay-cache") ? [1] : []
          content {
            name = "replay-cache"
            persistent_volume_claim {
              claim_name = module.nfs_replay_cache.claim_name
            }
          }
        }
        # optional, as on the Python Roles: a missing file records nothing.
        dynamic "volume" {
          for_each = contains([for m in local.ts_mounts[each.key] : m.volume], "viewing-db") ? [1] : []
          content {
            name = "viewing-db"
            secret {
              secret_name = "tv-viewing-db"
              optional    = true
            }
          }
        }
        # The Transcoder's encoder scratch, memory-backed as on the Python
        # one (main.tf) and counted against its limit.
        dynamic "volume" {
          for_each = each.value.gpu ? [{ name = "transcode", size = "256Mi" }, { name = "deinterlace", size = "512Mi" }] : []
          content {
            name = volume.value.name
            empty_dir {
              medium     = "Memory"
              size_limit = volume.value.size
            }
          }
        }
        image_pull_secrets {
          name = "registry-credentials"
        }
        image_pull_secrets {
          name = "ghcr-credentials"
        }
      }
    }
  }
  timeouts {
    create = "15m"
    update = "15m"
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

# The in-cluster addresses the Roles call each other on. ClusterIP. The
# public routes name tv-gateway (ingress_tv_contract) and tv-relay
# (tv_video_routes); the Relay and Gateway carry the Python Service's 60 s
# header timeout (main.tf, tv-press), since an Early copy's first playlist
# waits up to 20 s and a ladder start up to the Transcoder's startup timeout.
resource "kubernetes_service_v1" "tv_ts" {
  for_each = { for role, r in local.ts_roles : role => r if role != "recorder" }
  metadata {
    name      = each.value.name
    namespace = local.tv_namespace
    labels    = local.ts_labels[each.key]
    # Uptime Kuma checks /health on the two public Roles through this
    # Service (stacks/uptime-kuma internal-monitor-sync); the [External] tv
    # monitor checks the site, which the Python Edges still serve.
    annotations = contains(["gateway", "relay"], each.key) ? {
      "traefik.ingress.kubernetes.io/service.serverstransport" = "tv-tv-press@kubernetescrd"
      "uptime.viktorbarzin.me/internal-monitor"                = "true"
      "uptime.viktorbarzin.me/internal-monitor-name"           = each.value.name
      "uptime.viktorbarzin.me/internal-monitor-path"           = "/health"
    } : {}
  }
  spec {
    selector = local.ts_labels[each.key]
    port {
      port        = 80
      target_port = 8000
    }
  }
  depends_on = [kubernetes_manifest.tv_press_transport]
}

# Keeps one Relay serving through a node drain, as tv-edge's budget does for
# the Edges (main.tf).
resource "kubernetes_pod_disruption_budget_v1" "tv_relay" {
  metadata {
    name      = "tv-relay"
    namespace = local.tv_namespace
  }
  spec {
    min_available = "1"
    selector {
      match_labels = local.ts_labels.relay
    }
  }
}

# The Ready Relays, for the Relays themselves (roles.md Q8): a ring of their
# own, because the Python Edges' rendezvous hash and peer proofs are not
# shared with the TypeScript ones. Same shape as tv-edge-peers in main.tf.
resource "kubernetes_service_v1" "tv_relay_peers" {
  metadata {
    name      = "tv-relay-peers"
    namespace = local.tv_namespace
    labels    = local.ts_labels.relay
  }
  spec {
    cluster_ip = "None"
    selector   = local.ts_labels.relay
    port {
      name        = "http"
      port        = 8000
      target_port = 8000
    }
  }
}

# The Relay lists tv-relay-peers' EndpointSlices, through the Edges' read-only
# Role (main.tf).
resource "kubernetes_service_account_v1" "tv_relay" {
  metadata {
    name      = "tv-relay"
    namespace = local.tv_namespace
  }
  automount_service_account_token = true
}

resource "kubernetes_role_binding_v1" "tv_relay_peers_reader" {
  metadata {
    name      = "tv-relay-peers-reader"
    namespace = local.tv_namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.tv_edge_peers_reader.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.tv_relay.metadata[0].name
    namespace = local.tv_namespace
  }
}

# Control starts and adopts Media Jobs, through the Worker's Role (main.tf):
# Jobs in this namespace and a read of its own pod.
resource "kubernetes_service_account_v1" "tv_control" {
  metadata {
    name      = "tv-control"
    namespace = local.tv_namespace
  }
  automount_service_account_token = true
}

resource "kubernetes_role_binding_v1" "tv_control_media_jobs" {
  metadata {
    name      = "tv-control-media-jobs"
    namespace = local.tv_namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.tv_worker_media_jobs.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.tv_control.metadata[0].name
    namespace = local.tv_namespace
  }
}

# THE API CONTRACT'S FRONT DOOR (tv plan step 6, stage A, 2026-12-07).
#
# Connect calls are POSTs (and, for NO_SIDE_EFFECTS calls, optional GETs) to
# /tv.v1.<Service>/<Method>. This carve-out sends that prefix to the Gateway;
# every other path on the host still reaches the Python Edges. Traefik turns
# an ImplementationSpecific path into PathPrefix, so "/tv.v1." matches every
# service, and the longer prefix wins over the main ingress's "/".
#
# The same front door as the main ingress (main.tf) minus the Turnstile gate
# and Anubis, like /pair: the TV app and connect-es cannot solve a challenge,
# and the gate already lets every non-GET through, so only a Connect GET would
# have met it. real-ip first, for X-Real-Ip (viewing intake) and
# X-Client-Prefix (the video rate limiter keys on it), the ingress proof, and
# x402 as on the main ingress. No error pages: a Connect error is a JSON body
# on a 4xx or 5xx, and the error-pages middleware would replace the 5xx ones
# with HTML. tv.internal.v1 is not routed: those calls stay in the cluster.
# Cloudflare caches none of it (cloudflare-cache.tf, rule 1c).
module "ingress_tv_contract" {
  for_each = local.app_hosts
  source   = "../../modules/kubernetes/ingress_factory"
  host     = each.key
  name     = "${each.key}-contract"
  # ViewingService and ReportService sit under /api/viewers and /api/reports
  # on the Gateway (tv contract.md choice 4), so their cookies arrive. The
  # longer prefix wins over the main ingress's "/", and the Legacy beats
  # and reports under those paths stay on Python.
  ingress_path = ["/tv.v1.", "/api/viewers/tv.v1.", "/api/reports/tv.v1."]
  namespace    = kubernetes_namespace.tv.metadata[0].name
  service_name = kubernetes_service_v1.tv_ts["gateway"].metadata[0].name
  port         = 80

  dns_type         = "none"
  homepage_enabled = false
  tls_secret_name  = var.tls_secret_name
  anti_ai_scraping = false
  # auth = "app": the Gateway checks the session cookie or TV bearer on each call
  auth                    = "app"
  skip_error_pages        = true
  skip_default_rate_limit = true
  extra_middlewares = [
    "traefik-real-ip@kubernetescrd",
    "tv-ingress-proof@kubernetescrd",
    "traefik-x402@kubernetescrd",
    "traefik-f1-rate-limit@kubernetescrd",
  ]
}

# THE VIDEO PATH (tv plan step 6, stage B, 2026-12-07).
#
# Every frozen video URL the TypeScript Relay serves (port map roles.md 2.2)
# goes to tv-relay; the site, the Legacy JSON API and everything else stays on
# the Python Edges through the main ingress (main.tf). One IngressRoute,
# because two of the carve-backs below need a regular expression, which an
# Ingress path cannot hold. Its priorities sit above every Ingress on the
# host (an Ingress router's priority is its rule's length, well under 1000).
#
# Middlewares as on the main ingress, minus the Turnstile gate and Anubis,
# which already let every one of these paths through (stacks/turnstile-gate,
# tv-app-paths): real-ip for X-Real-Ip and X-Client-Prefix, retry, error
# pages, CSP, x402 and the video rate limiter keyed on X-Client-Prefix.
# crowdsec, strip-client-identity and compress are entrypoint middlewares.
# Cloudflare's cache rules (cloudflare-cache.tf) match the same paths as before.
#
# STILL ON PYTHON, at a higher priority (python_routes below):
#   - /replays/early/<race>/status, a Legacy JSON read the Relay does not
#     serve (it is GetEarlyCopy on the Gateway);
#   - /watch/f1/... and any other /watch/ link that is not a Channel's, by
#     not being listed here: an F1 stream is a Channel now, so the Relay
#     serves only /watch/channel/.
# The extracted sites' Feed paths (aceztrims, ppv, /feed/<sig>/f1/...) moved
# to the Relay with its F1Feeds renewal, and /watch/channel/ with its Watch
# links, both on image 0c8382ed (2026-12-07).
locals {
  tv_host = "tv.viktorbarzin.me"
  tv_video_middlewares = [
    { name = "real-ip", namespace = "traefik" },
    { name = "retry", namespace = "traefik" },
    { name = "error-pages", namespace = "traefik" },
    { name = "csp-headers", namespace = "traefik" },
    { name = "x402", namespace = "traefik" },
    { name = "f1-rate-limit", namespace = "traefik" },
  ]
  relay_routes = join(" || ", [
    "Path(`/proxy`)",
    "Path(`/relay`)",
    "PathPrefix(`/feed/`)",
    "PathPrefix(`/transcode/`)",
    "PathPrefix(`/peer/`)",
    "PathPrefix(`/replays/library/hls/`)",
    "Path(`/replays/cache/stream`)",
    "Path(`/replays/cache/download`)",
    "PathPrefix(`/replays/early/`)",
    "PathPrefix(`/recordings/`)",
    "PathPrefix(`/watch/channel/`)",
  ])
  python_routes = join(" || ", [
    "PathRegexp(`^/replays/early/[^/]+/status$`)",
  ])
}

resource "kubernetes_manifest" "tv_video_routes" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "tv-video"
      namespace = local.tv_namespace
    }
    spec = {
      entryPoints = ["websecure"]
      routes = concat(local.python_edge ? [
        {
          match       = "Host(`${local.tv_host}`) && (${local.python_routes})"
          kind        = "Rule"
          priority    = 10100
          middlewares = local.tv_video_middlewares
          services = [{
            name             = kubernetes_service.tv.metadata[0].name
            port             = 80
            serversTransport = "tv-press"
          }]
        },
        ] : [], [
        {
          match       = "Host(`${local.tv_host}`) && (${local.relay_routes})"
          kind        = "Rule"
          priority    = 10000
          middlewares = local.tv_video_middlewares
          services = [{
            name             = kubernetes_service_v1.tv_ts["relay"].metadata[0].name
            port             = 80
            serversTransport = "tv-press"
          }]
        },
      ])
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
}

# THE WEBSITE (2026-12-08). Viktor switched tv.viktorbarzin.me from the
# SvelteKit site (tv frontend/, on the Python Edges) to the React site (tv
# web/, on the Gateway), fixing forward after the switch.
#
# ROLLBACK: set site_on_gateway = false and apply. The IngressRoute goes, and
# every path below falls back to the main ingress (main.tf), so the Python
# Edges serve the SvelteKit site again. Nothing else changes.
#
# Only the site's own paths are listed: a path left off falls through to
# Python, so a page missed here shows the old site, and no Legacy route an
# old TV build or an old tab calls can move by mistake. ON PYTHON, by not
# being listed: /api/... (the Legacy API), /watch/f1/..., /replays/<JSON
# routes> and /handoff/. Sign-in, /pair, /app and the update check moved to
# the Gateway on 2026-12-08 (tv_gateway_plain_routes, below).
#
# OPEN SVELTEKIT TABS. SvelteKit's files are under /_app/immutable/<dir>/
# (assets, chunks, entry, nodes, workers) and /_app/env.js; web/'s Vite build
# puts its hashed files straight in /_app/immutable/. So only a file with no
# folder goes to the Gateway, and an old tab's chunk still reaches the Python
# image, which carries the last five SvelteKit builds. /_app/version.json is
# the Gateway's. That ends with the Python Edges.
#
# Priority 10200 sits above tv_video_routes (10000), because a page load of
# /recordings/ must reach the Gateway while /recordings/<signed path> stays
# on the Relay. The middlewares are the main ingress's, in its order,
# Turnstile gate and Anubis included (the gate's tv-app-paths rule passes
# the same assets as before).
locals {
  site_on_gateway = true

  tv_site_middlewares = [
    { name = "real-ip", namespace = "traefik" },
    { name = "strip", namespace = "turnstile-gate" },
    { name = "retry", namespace = "traefik" },
    { name = "error-pages", namespace = "traefik" },
    { name = "csp-headers", namespace = "traefik" },
    { name = "auth", namespace = "turnstile-gate" },
    { name = "anubis", namespace = "turnstile-gate" },
    { name = "x402", namespace = "traefik" },
    { name = "f1-rate-limit", namespace = "traefik" },
  ]
  # The pages of web/src/routes, with and without their trailing slash.
  site_pages = join(" || ", [
    "Path(`/`)",
    "Path(`/f1`)",
    "Path(`/f1/`)",
    "Path(`/guide`)",
    "Path(`/guide/`)",
    "Path(`/recordings`)",
    "Path(`/recordings/`)",
    "Path(`/replays`)",
    "Path(`/replays/`)",
    "Path(`/watch`)",
    "Path(`/watch/`)",
    "Path(`/account`)",
    "Path(`/account/`)",
    "Path(`/install`)",
    "Path(`/install/`)",
    "Path(`/report`)",
    "PathPrefix(`/report/`)",
    "Path(`/channels`)",
    "PathPrefix(`/channels/`)",
    "PathPrefix(`/admin/viewing`)",
    "PathPrefix(`/admin/channels`)",
    "PathPrefix(`/s/`)",
    "PathPrefix(`/p/`)",
    # The watch party's socket: web/ sends binary protobuf frames, which only
    # the Gateway reads (Python reads JSON text frames). A SvelteKit tab still
    # open from before the switch loses its party here until it reloads.
    "Path(`/api/party/ws`)",
  ])
  # The web build's own files (web/vite.config.ts; publicDir is tv
  # frontend/static).
  site_assets = join(" || ", [
    "Path(`/_app/version.json`)",
    "PathRegexp(`^/_app/immutable/[^/]+$`)",
    "Path(`/sw.js`)",
    "Path(`/manifest.webmanifest`)",
    "Path(`/favicon.ico`)",
    "Path(`/apple-touch-icon.png`)",
    "Path(`/robots.txt`)",
    "PathPrefix(`/icons/`)",
    "PathPrefix(`/logos/`)",
  ])
}

resource "kubernetes_manifest" "tv_site_routes" {
  count = local.site_on_gateway ? 1 : 0
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "tv-site"
      namespace = local.tv_namespace
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match       = "Host(`${local.tv_host}`) && (${local.site_pages} || ${local.site_assets})"
        kind        = "Rule"
        priority    = 10200
        middlewares = local.tv_site_middlewares
        services = [{
          name             = kubernetes_service_v1.tv_ts["gateway"].metadata[0].name
          port             = 80
          serversTransport = "tv-press"
        }]
      }]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
}

# PYTHON OFF (2026-12-08). Viktor retired the Python server once the
# household televisions could update through the Gateway. With python_edge
# false, tv-edge runs no pod, the main ingress (main.tf) sends every path no
# other route names to tv-gateway instead of the `tv` Service, and the
# /replays/early/<race>/status carve-back above goes, so the Relay answers it.
# A Legacy API call then gets the Gateway's answer (its web shell or a 404).
#
# ROLLBACK: set python_edge = true and apply. tv-edge starts two pods of the
# last Python image the deploy pipeline set, and the fall-through returns to
# them.
locals {
  python_edge = false
}

# THE PLAIN ROUTES THE GATEWAY TOOK OVER FROM PYTHON (2026-12-08). Viktor
# asked to move every path still on the Python Edges to the TypeScript
# server, in stages, fixing forward. Each stage has a flag here; set it to
# false and apply to send its paths back to the main ingress (main.tf) and
# so to the Python Edges.
#
# Stage 1, gateway_app_release: the TV app's update check and download, the
# short Install address and the F1 calendar route outside players read
# (tv server/roles/gateway/src/app-release/service.ts, f1/calendar.ts). The
# household televisions on builds before 32863 check /api/app/latest at
# every launch, so this answer has to keep working until each has updated.
#
# Stage 2, gateway_sign_in: sign-in, sign-up, the OIDC callback, sign-out
# and the /join/ access-request pages (server/roles/gateway/src/accounts/),
# all together, since a start on one side and a callback on the other could
# lose the state cookie. /admin/login moves with them through its own
# carve-out in main.tf, which keeps forward-auth and the ingress proof. The
# Gateway sets the same tv_* cookies under the same ADMIN_SESSION_KEY as
# Python, and keeps reading the pre-rebrand f1_* names (cookie-rename.ts),
# so a session made on either side works on both.
#
# Stage 3, gateway_pair: /pair, the phone page that approves a television's
# code, through its own carve-out in tv-pairing.tf (no Turnstile or Anubis).
# The Gateway's PairingService serves the TV app's side of pairing since
# the cut-over.
#
# Stage 4, gateway_webhook: the tv repo's Forgejo webhook for user reports
# (server/roles/gateway/src/reports/webhook.ts), signed over its raw body.
# No call reached it through Traefik in the 7 days to 2026-12-08.
#
# The middlewares are the main ingress's, as on tv-site, so a request meets
# the same Turnstile gate and Anubis rules as before (the gate's
# tv-app-paths rule passes these paths).
locals {
  gateway_app_release = true
  gateway_sign_in     = true
  gateway_pair        = true
  gateway_webhook     = true

  gateway_plain_paths = concat(
    local.gateway_app_release ? [
      "Path(`/api/app/latest`)",
      "Path(`/api/app/tv.apk`)",
      "Path(`/app`)",
      "Path(`/api/schedule`)",
    ] : [],
    local.gateway_sign_in ? [
      "Path(`/login`)",
      "Path(`/signup`)",
      "Path(`/signup/go`)",
      "Path(`/auth/callback`)",
      "Path(`/logout`)",
      "PathPrefix(`/join/`)",
    ] : [],
    local.gateway_webhook ? [
      "Path(`/api/reports/hooks/forgejo`)",
    ] : [],
  )
}

resource "kubernetes_manifest" "tv_gateway_plain_routes" {
  count = length(local.gateway_plain_paths) > 0 ? 1 : 0
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "tv-gateway-plain"
      namespace = local.tv_namespace
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match       = "Host(`${local.tv_host}`) && (${join(" || ", local.gateway_plain_paths)})"
        kind        = "Rule"
        priority    = 10200
        middlewares = local.tv_site_middlewares
        services = [{
          name             = kubernetes_service_v1.tv_ts["gateway"].metadata[0].name
          port             = 80
          serversTransport = "tv-press"
        }]
      }]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
}
