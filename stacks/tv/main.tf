variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }
variable "redis_host" { type = string }
variable "discord_f1_guild_id" { type = string }
variable "discord_f1_channel_ids" { type = string }

locals {
  rg = local.restart_groups.user_facing # the restart group of every namespace and pod here
}

resource "kubernetes_namespace" "tv" {
  metadata {
    name = "tv"
    labels = merge({
      "istio-injection" : "disabled"
      tier                                    = local.tiers.aux
      "chrome-service.viktorbarzin.me/client" = "true"
      # Opt out of the Kyverno-generated tier-4-aux quota (requests.memory
      # 3Gi); the namespace quota below replaces it. See that resource.
      "resource-governance/custom-quota" = "true"
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Namespace quota, replacing the generated tier-4-aux one (opted out by the
# resource-governance/custom-quota label above). ADR-0029 in the tv repo
# runs the app as three Roles: two Edges and a Transcoder that roll with a surge
# pod, and a Worker that is recreated. Memory requests at the peak of a rollout
# come to about 3.7Gi (three Edges at 384Mi, two Transcoders at 512Mi, the
# Worker at 1Gi, Anubis and wt-tracker at 320Mi, the source-guard Job at
# 256Mi until it was retired in 2026-11; since 2026-10-16 also the Watcher at
# 256Mi, watcher.tf), over the generated quota's 3Gi. A surge pod over quota is refused by
# the ReplicaSet controller and the rollout stalls, which is the stall ADR-0029
# exists to remove. Only requests.memory moves; the other three values are the
# tier-4-aux defaults the generated quota set (live 2026-10-11: requests.cpu 2,
# limits.memory 16Gi, pods 20). Limits at the same peak come to about 13.7Gi,
# and 14.7Gi since the Transcoder's limit went to 2560Mi (2026-11-01). The
# Edges went to 2Gi on 2026-11-09 for Server preloads (three at the peak:
# +1.5Gi, about 16.2Gi), so limits.memory is 20Gi. Requests are unchanged.
# The Edges went to 3Gi on 2026-12-02 (three at the peak: +3Gi, about
# 19.2Gi, still under 20Gi; requests at the peak about 4.6Gi of 6Gi).
# The dark TypeScript Roles (typescript.tf, 2026-12-07) add about 1.4Gi of
# requests and 7Gi of limits, so the peak comes to about 6Gi of requests and
# 26Gi of limits: requests.memory 8Gi and limits.memory 32Gi.
resource "kubernetes_resource_quota_v1" "tv" {
  metadata {
    name      = "tv-quota"
    namespace = kubernetes_namespace.tv.metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"    = "2"
      "requests.memory" = "8Gi"
      "limits.memory"   = "32Gi"
      pods              = "20"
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
      name      = "tv-secrets"
      namespace = "tv"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tv-secrets"
      }
      dataFrom = [{
        extract = {
          key = "tv"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.tv]
}

# The shared Redis as the ACL user tv: only this namespace's own key of Vault
# secret/redis/users (docs/runbooks/redis-acl.md). One URL per db the app
# uses; the tv code builds every client from these two env vars
# (tv/shared_redis.py, tv/channels/store.py). Every Deployment that talks to
# Redis reads both: edge and worker through local.tv_env_secrets, transcoder,
# watcher and recorder by hand. Reloader (auto) rolls them on a rotation.
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "tv-redis"
      namespace = "tv"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tv-redis"
        template = {
          engineVersion = "v2"
          data = {
            SHARE_REGISTRY_REDIS_URL = "redis://tv:{{ .password }}@${var.redis_host}:6379/11"
            CHANNELS_REDIS_URL       = "redis://tv:{{ .password }}@${var.redis_host}:6379/12"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "tv"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.tv]
}

# Pull the chrome-service bearer token into this namespace as a separate
# Secret so the verifier can reach the in-cluster Playwright pool.
resource "kubernetes_manifest" "chrome_service_client_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "chrome-service-client-secrets"
      namespace = "tv"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "chrome-service-client-secrets"
      }
      dataFrom = [{
        extract = {
          key = "chrome-service"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.tv]
}

# The visitor and viewing record's database password (tv ADR-0014), from
# the Vault database engine's static role `pg-tv`.
#
# MOUNTED AS A FILE, NOT AN ENV VAR, and marked for Reloader to ignore. The
# Deployments below carry reloader.stakater.com/auto, so any Secret they
# reference by env would restart them on every rotation, at whatever time
# the rotation lands, and a restart during a session takes the stream away from
# everyone watching. Instead the app hands asyncpg a password callable that
# re-reads this file for each new connection, so a rotation reaches it through
# the kubelet's refresh of the mounted file and nothing restarts. The rotation
# itself is pinned to Tuesday in stacks/vault for the gap that remains before
# ESO's next refresh.
resource "kubernetes_manifest" "viewing_db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "tv-viewing-db"
      namespace = "tv"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tv-viewing-db"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/ignore" = "true"
            }
          }
          data = {
            password = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-tv"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.tv]
}

# Replay torrent cache. Shares the servarr qBittorrent downloads export so the
# backend can serve a file while qBittorrent is still writing it — a PVC cannot
# cross namespaces, so this is a second claim onto the same NFS path rather than
# a second copy of the data. Subdirectory of the export, so F1 replays stay
# separate from everything else servarr downloads.
module "nfs_replay_cache" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "tv-replay-cache"
  namespace          = kubernetes_namespace.tv.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/servarr/downloads/f1-replays"
  storage            = "200Gi"
  access_modes       = ["ReadWriteMany"]
  storage_class_name = "nfs-pve"
}

# The app's data volume from the ADR-0029 cutover on (tv repo): replay
# library, Early copies, the TV app and the small JSON state files. ReadWriteMany
# because the Edges mount it read-only beside the Worker, which is the only Role
# that writes it.
#
# The directory the single pre-cutover Deployment used through a ReadWriteOnce
# claim (f1-stream-data-host, removed 2026-10-12 with its data left in place).
# An access mode cannot change on an existing claim, so this is a second static
# PV and claim onto /srv/nfs/f1-stream (copied to /srv/nfs/tv at the tv rename). The cutover first used a dynamic claim filled
# by a copy Job; the directory turned out to hold 46.7 GiB (46.5 GiB of it the
# replay library) and copied at about 5 MB/s, so on 2026-10-12 Viktor chose to
# point at the existing directory instead. The NFS CSIDriver has
# attachRequired: false, so the access mode is not enforced across nodes
# either way.
module "nfs_data" {
  source     = "../../modules/kubernetes/nfs_volume"
  name       = "tv-data-shared"
  namespace  = kubernetes_namespace.tv.metadata[0].name
  nfs_server = var.nfs_server
  nfs_path   = "/srv/nfs/tv"
  # Nominal on NFS, which enforces no size. REPLAY_LIBRARY_CAP_GB (180)
  # below is what bounds the library.
  storage            = "200Gi"
  access_modes       = ["ReadWriteMany"]
  storage_class_name = "nfs-pve"
}

# The app runs as the TypeScript Roles in typescript.tf. The Python server
# (tv-edge, tv-transcoder, tv-worker, tv-watcher, tv-recorder) was retired
# on 2026-12-08 and its Deployments, Services and budget deleted; git history
# of this file holds them. What stays here is shared with the TypeScript
# Roles: the namespace, its Secrets and volumes, the env below, the 60 s
# ServersTransport, two Roles their accounts bind to, and the ingresses.

locals {

  # Plain env shared by the TypeScript Gateway, Relay and Control
  # (ts_app_env in typescript.tf). Kept as an ORDERED LIST, never a map: Kubernetes expands $(VAR)
  # only against entries earlier in the list, and a map would sort by key. The
  # Transcoder reads none of these and has its own short list.
  tv_env_values = [
    # Early copies of HDR replays (app ADR-0024). Off in the app by default;
    # on here now that the Worker's gpumem declaration fits one.
    { name = "REPLAY_EARLY_HDR", value = "1" },
    # Member sign-in and the membership check (tv ADR-0025, ADR-0021;
    # members.tf). The issuer and client id are public; the client secret and
    # the Authentik API token come from the Secret members.tf writes. Unset,
    # /login answers 503 and nothing else changes, so the image and this stack
    # can land in either order.
    { name = "OIDC_ISSUER", value = "https://authentik.viktorbarzin.me/application/o/${authentik_application.tv.slug}/" },
    { name = "OIDC_CLIENT_ID", value = authentik_provider_oauth2.tv.client_id },
    # MEMBER_GROUP is what images before ADR-0042 read; later ones read
    # MEMBER_GROUPS and approve Access requests into TV Users by its pk.
    { name = "MEMBER_GROUP", value = data.authentik_group.home_users.name },
    { name = "MEMBER_GROUPS", value = "${data.authentik_group.home_users.name},${module.tv_users.group_name}" },
    { name = "TV_USERS_GROUP_ID", value = module.tv_users.group_id },
    # TV Trial (members.tf): the app adds households on a trial to it and
    # removes them on approval, denial or expiry. Unset means no trials.
    { name = "TV_TRIAL_GROUP", value = authentik_group.tv_trial.name },
    { name = "TV_TRIAL_GROUP_ID", value = authentik_group.tv_trial.id },
    { name = "DISCORD_CHANNELS", value = var.discord_f1_channel_ids },
    # Verifier connects to in-cluster headed Chromium pool — see
    # stacks/chrome-service/. Falls back to in-process headless if unset.
    # 2026-06-04: migrated WS (:3000 / path-token) → CDP (:9222 /
    # NetworkPolicy-gated). Token is no longer needed for the
    # connection itself; the chrome-service-client-secrets ExternalSecret
    # above stays in place because the snapshot endpoint (dev-box only,
    # not used by tv) reuses the same Vault key.
    #
    # Deliberately NOT repointed at chrome-fleet, which the playback guard's
    # design (tv docs/archive/playback-guard.md) proposed as build step 2.
    # Two things measured 2026-09-05 say that swap would be a regression
    # rather than a fix:
    #   - chrome-fleet:8080 is the lease broker, not a CDP endpoint. Its
    #     /json/version returns the FleetView HTML page, so
    #     connect_over_cdp() against it fails. Leasing is a code change
    #     (tv/chrome_fleet.py), not an env value.
    #   - the address below now answers. From this pod,
    #     chrome-service:9222/json/version returned 200 Chrome/147.0.7727.55.
    #     The connection-refused the design recorded was the neko container
    #     in that pod being taskless after a restart; the pod has since
    #     restarted again and reads 3/3 Running.
    { name = "CHROME_CDP_URL", value = "http://chrome-service.chrome-service.svc.cluster.local:9222" },
    # The streamed extractor resolves embed pages by loading them in a
    # browser, and leases a worker from the fleet broker to do it rather
    # than holding the single chrome-service instance above for a whole
    # extraction run. Without this the extractor logs that the var is
    # unset and returns no streams, which is how it shipped on
    # 2026-09-06: registered, deployed, and quietly yielding nothing.
    # Note this is the BROKER, not a CDP endpoint — :8080 serves
    # /acquire and /release, and the worker's own podIP:9222 is what
    # gets dialled. See tv/chrome_fleet.py.
    { name = "CHROME_FLEET_URL", value = "http://chrome-fleet.chrome-service.svc.cluster.local:8080" },
    # Replay torrent streaming: qBittorrent does the fetching (auth is
    # bypassed for 10.0.0.0/8, so no credentials), we read the partial
    # file off the shared export.
    { name = "QBITTORRENT_URL", value = "http://qbittorrent.servarr.svc" },
    { name = "REPLAY_CACHE_DIR", value = "/replay-cache" },
    # qBittorrent's own view of the same directory, for savepath on add.
    { name = "REPLAY_CACHE_REMOTE_DIR", value = "/downloads/f1-replays" },
    { name = "REPLAY_CACHE_CAP_GB", value = "150" },
    # The converted library's own ceiling, and a DIFFERENT thing from the
    # torrent cache above it: this one bounds `/data/replays-mp4`, the
    # seekable mp4s plus their HLS ladders, which is what a viewer plays
    # days after the torrent is gone.
    #
    # SET EXPLICITLY ON 2026-09-11. It was unset, so the cap was the code
    # default in tv/f1/replays/library.py:617 — `int(os.getenv(
    # "REPLAY_LIBRARY_CAP_GB", "120")) * 1024**3`, i.e. 120 GiB. Note the
    # units: GiB, not GB, and `int()` rather than the `float()` the cache
    # cap above uses, so this value must stay a whole number.
    #
    # WHY 180 AND NOT THE 120 IT WAS, measured in-pod on 2026-09-11.
    # `/data/replays-mp4` holds 56,914,498,254 B (53.0 GiB) in three
    # sessions, and each session is its mp4 plus its ladder:
    #     68fbb492  9,082,285,192 + 12,159,955,298 = 21.24 GB (19.78 GiB)
    #     67e70279  7,282,644,360 + 10,562,067,486 = 17.84 GB (16.62 GiB)
    #     ed641a9a  7,275,450,051 + 10,552,091,230 = 17.83 GB (16.60 GiB)
    # A race weekend is FIVE sessions. Against the old 120 GiB cap only
    # 67.0 GiB was left, so a weekend needed 88.4 GiB at the mean session
    # size and 98.9 GiB at the largest, and BOTH exceed what was free.
    # The refusal was therefore not a corner case, it was the expected
    # outcome partway through the weekend — and the cap REFUSES rather
    # than evicting, so the symptom is a session that never arrives.
    # 180 GiB covers the resident 53.0 plus a worst-case weekend at 98.9
    # plus one more largest-session of slack (19.8) = 171.7, with a little
    # rounding room.
    # Honest limit on that arithmetic: all three held sessions are RACES,
    # so sizing practice and qualifying at a race's bitrate is pessimistic.
    # Pessimism is the cheap direction here, because the cost of being
    # wrong low is a silently missing session on a race weekend.
    #
    # WHY NOT SIMPLY HUGE. The volume behind this is shared, so the cap is
    # the only thing keeping f1 off everyone else's disk. Measured the
    # same day: `192.168.1.127:/srv/nfs/f1-stream` reports 4,327,881,048,064
    # B total and 904,448,180,224 B (842.3 GiB) available at 79% used, and
    # that pool is the `/srv/nfs` filesystem shared by 41 namespaces (40
    # besides this one, counted over the `nfs-pve` PVs). 180 GiB lets f1
    # grow by at most 127 GiB from today, which is 15% of the remaining
    # slack and leaves ~715 GiB for everyone else. Unbounded, f1 alone
    # would take the volume past the 95% where PVFillingUp pages.
    { name = "REPLAY_LIBRARY_CAP_GB", value = "180" },
    # Peer-assisted delivery. The backend injects these into the served
    # HTML shell as `window.__TV_CONFIG__` (tv/runtime_config.py),
    # rather than the frontend baking them at build time, because the
    # frontend is built once into the image while the tracker URL is
    # deployment config that follows the ingress.
    #
    # UNSET MEANS OFF, deliberately: p2pSettings treats a missing tracker
    # list as "peer-assist disabled", so a viewer then pulls every segment
    # over HTTP exactly as before. That keeps a feature which opens WebRTC
    # connections between viewers' browsers behind a single env var.
    #
    # The tracker is the in-cluster wt-tracker (see wt-tracker.tf), served
    # under /tracker on tv, the product's only host since 2026-10-29
    # (tv ADR-0053).
    { name = "P2P_TRACKERS", value = "wss://tv.viktorbarzin.me/tracker" },
    # STUN only, no TURN. A STUN server learns a candidate address and
    # carries no media, so this leaks less than the segment request that
    # follows it; TURN would relay the video itself and defeat the point.
    # Google's public STUN is used because it costs nothing and we do not
    # run one — if that ever matters, coturn in-cluster is the swap.
    { name = "P2P_STUN", value = "stun:stun.l.google.com:19302" },
    # Peer assist is OFF for live, on for replays, since 2026-09-18.
    #
    # It was never carrying live traffic worth the machinery. Measured
    # at the live edge over 16 samples, peers moved 0.1 KB against
    # 85.9 MB total, because a live viewer's neighbours are all inside
    # the same few seconds of the same playlist and have nothing the
    # CDN has not already sent. Replays are the opposite shape and keep
    # it, so the code stays and only the live path is gated.
    #
    # Set to 1 to put it back without a code change.
    { name = "P2P_LIVE", value = "0" },
    # The visitor and viewing record (app repo ADR-0014). The URL carries
    # no password: the app reads it from the mounted file below on every
    # new connection, which is what lets a rotation land without a
    # restart (see the ExternalSecret above). Unset or unreachable, the
    # app records nothing and serves exactly as before.
    { name = "VIEWING_DATABASE_URL", value = "postgresql://tv@${var.postgresql_host}:5432/tv" },
    { name = "VIEWING_DATABASE_PASSWORD_FILE", value = "/secrets/viewing-db/password" },
    # Where the daily job asks which other homelab hosts and Authentik
    # usernames a viewer's address used that week. One batched query a
    # day, never during a session.
    { name = "LOKI_URL", value = "http://loki.monitoring.svc.cluster.local:3100" },
    # User reports (app repo ADR-0038 to ADR-0040, build contract
    # docs/design/2026-10-16-user-reports-build-contract.md). The intake
    # job gathers Loki and Prometheus evidence, asks the f1-report-intake
    # agent in claude-agent-service for a verdict, and files the issue on
    # viktor/tv as tv-feedback-bot. Mail goes From f1@, which the
    # mailserver's aliases.txt authorises for the spam@ login.
    { name = "PROMETHEUS_URL", value = "http://prometheus-server.monitoring.svc.cluster.local" },
    # tv since 2026-10-29 (tv ADR-0053); f1 redirects there
    # (f1-redirect.tf).
    { name = "PUBLIC_BASE_URL", value = "https://tv.viktorbarzin.me" },
    { name = "REPORTS_FORGEJO_API", value = "https://forgejo.viktorbarzin.me/api/v1" },
    { name = "REPORTS_REPO", value = "viktor/tv" },
    { name = "REPORTS_INTAKE_URL", value = "http://claude-agent-service.claude-agent.svc.cluster.local:8080" },
    { name = "REPORTS_NTFY_URL", value = "https://ntfy.viktorbarzin.me" },
    { name = "REPORTS_NTFY_TOPIC", value = "fixer" },
    { name = "REPORTS_SMTP_HOST", value = "mailserver.mailserver.svc.cluster.local" },
    { name = "REPORTS_SMTP_PORT", value = "587" },
    { name = "REPORTS_SMTP_USER", value = "spam@viktorbarzin.me" },
    { name = "REPORTS_SMTP_FROM", value = "f1@viktorbarzin.me" },
    # Product events and errors (telemetry.tf, infra ADR-0041). Without
    # TELEMETRY_WRITE_KEY the app sends nothing.
    { name = "TELEMETRY_HOST", value = "http://event-pipeline.rybbit.svc.cluster.local" },
    { name = "TELEMETRY_ENVIRONMENT", value = "production" },
  ]

  # Secret-backed env shared by the Edge and the Worker.
  tv_env_secrets = [
    # The shared Redis as the ACL user tv: db 11 (share registry, stream
    # health, viewer counts, devices) and db 12 (channels). Not optional, so
    # a pod started before ESO has written the keys waits instead of using
    # the app's password-less default (redis_external_secret below).
    { name = "SHARE_REGISTRY_REDIS_URL", secret = "tv-redis", key = "SHARE_REGISTRY_REDIS_URL", optional = false },
    { name = "CHANNELS_REDIS_URL", secret = "tv-redis", key = "CHANNELS_REDIS_URL", optional = false },
    # Signs the admin session cookie, and the URLs and internal header the
    # Roles pass each other. Unset, the app issues and accepts nothing rather
    # than signing with a guessable key. The Transcoder sets it on its own.
    { name = "ADMIN_SESSION_KEY", secret = "tv-secrets", key = "admin_session_key", optional = false },
    # Pinned on 2026-11-01 before the rebrand renamed the labels these were
    # derived with (tv plan 2026-11-01-tv-rebrand, finding 1): they sign Feed
    # paths, key the stored feed ids and sign playback-report tokens, so they
    # must keep their values. Required, so a missing pin fails the rollout
    # instead of silently deriving new keys.
    { name = "URL_SIGNING_KEY", secret = "tv-secrets", key = "url_signing_key", optional = false },
    { name = "FEED_ID_KEY", secret = "tv-secrets", key = "feed_id_key", optional = false },
    { name = "PLAYBACK_REPORT_KEY", secret = "tv-secrets", key = "playback_report_key", optional = false },
    { name = "OIDC_CLIENT_SECRET", secret = "tv-members", key = "oidc_client_secret", optional = false },
    { name = "AUTHENTIK_API_TOKEN", secret = "tv-members", key = "authentik_api_token", optional = false },
    # Can add users to TV Users, and add and remove them on TV Trial, and
    # nothing else (members.tf, ADR-0042, tv ADR 2026-11-02-new-households-start-on-a-trial).
    { name = "AUTHENTIK_APPROVER_TOKEN", secret = "tv-members", key = "authentik_approver_token", optional = true },
    { name = "DISCORD_TOKEN", secret = "tv-secrets", key = "discord_user_token", optional = false },
    # The startup session notice (a pod restarting mid-session) posts to the
    # same #alerts webhook tv-guard-secrets carries in this namespace
    # (watcher.tf). A television taking a new build is log-only since
    # 2026-11-10.
    # optional=true so the pod starts before that ExternalSecret has
    # synced; the app logs the line instead of posting it when unset.
    { name = "TV_SLACK_WEBHOOK", secret = "tv-guard-secrets", key = "slack_webhook", optional = true },
    # Wanted sessions (app repo ADR-0015) post "ready" to #f1 through this
    # incoming webhook. It comes from the Vault "tv" key through the
    # dataFrom.extract ExternalSecret above; optional=true so the pod
    # starts before the key exists, and the app skips the message.
    { name = "SLACK_TV_WEBHOOK_URL", secret = "tv-secrets", key = "slack_tv_webhook_url", optional = true },
    # Session notifications (app repo ADR-0020) sign Web Push with this
    # VAPID identity, from the Vault "tv" key through the same
    # dataFrom.extract ExternalSecret. optional=true: with any of the
    # three missing the app keeps notifications off and hides the bell.
    { name = "PUSH_VAPID_PRIVATE_KEY", secret = "tv-secrets", key = "push_vapid_private_key", optional = true },
    { name = "PUSH_VAPID_PUBLIC_KEY", secret = "tv-secrets", key = "push_vapid_public_key", optional = true },
    { name = "PUSH_VAPID_SUBJECT", secret = "tv-secrets", key = "push_vapid_subject", optional = true },
    # Replays feature (app repo ADR-0002). optional=true so the pod still
    # starts before the Reddit app credentials exist; the app treats missing
    # creds as "replays off" (logs "Replays pipeline disabled"). The
    # ExternalSecret above uses dataFrom.extract on the Vault "tv"
    # key, so adding reddit_client_id / reddit_client_secret there auto-syncs
    # them into this Secret — no ExternalSecret change needed, just a pod
    # restart to pick them up.
    { name = "REDDIT_CLIENT_ID", secret = "tv-secrets", key = "reddit_client_id", optional = true },
    { name = "REDDIT_CLIENT_SECRET", secret = "tv-secrets", key = "reddit_client_secret", optional = true },
    # User reports. All optional: each piece of the pipeline turns itself
    # off when its secret is missing, and reports are still stored.
    { name = "REPORTS_FORGEJO_TOKEN", secret = "tv-secrets", key = "reports_forgejo_token", optional = true },
    { name = "REPORTS_WEBHOOK_SECRET", secret = "tv-secrets", key = "reports_webhook_secret", optional = true },
    { name = "REPORTS_INTAKE_TOKEN", secret = "tv-secrets", key = "reports_intake_token", optional = true },
    { name = "REPORTS_NTFY_TOKEN", secret = "tv-secrets", key = "reports_ntfy_token", optional = true },
    { name = "REPORTS_SMTP_PASSWORD", secret = "tv-secrets", key = "reports_smtp_password", optional = true },
    # The Cloudflare cache profile (cloudflare-analytics.tf). Read on the
    # Edge holding the scheduler lease; without it the job does nothing.
    { name = "CF_ANALYTICS_TOKEN", secret = "tv-cloudflare-analytics", key = "token", optional = true },
    # The Write key and GlitchTip DSN (telemetry.tf). optional=true so an
    # image without telemetry, or the Secret not yet written, changes nothing.
    { name = "TELEMETRY_WRITE_KEY", secret = "tv-telemetry", key = "write_key", optional = true },
    { name = "SENTRY_DSN", secret = "tv-telemetry", key = "sentry_dsn", optional = true },
  ]

  tv_namespace = kubernetes_namespace.tv.metadata[0].name
}

# A Channel press may take up to 40 s on the Edge (`CAPTURE_DEADLINE_S` in
# the tv repo's tv/channels/service.py; the web and TV clients send
# `budget_ms` 40000 for a `slow` Channel) and answers only when it ends.
# Traefik's global serversTransport gives a backend 30 s to send its response
# headers (stacks/traefik/modules/traefik/main.tf), so a press that found a
# playlist after 30 s reached the viewer as a 504 from error-pages
# (2026-11-02: rushsport-uk, `outcome=playlist ms=30496` in the tv log, 504 at
# 30.014 s in the Traefik log). 60 s is the 40 s press cap plus margin for the
# race grace and the reply. Same pattern as stacks/terminal and
# stacks/woodpecker.
resource "kubernetes_manifest" "tv_press_transport" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "ServersTransport"
    metadata = {
      name      = "tv-press"
      namespace = kubernetes_namespace.tv.metadata[0].name
    }
    spec = {
      forwardingTimeouts = {
        responseHeaderTimeout = "60s"
      }
    }
  }
}

# Read access to EndpointSlices, which the Relays use to find each other
# (tv-relay-peers, typescript.tf). Named for the Python Edges
# (tv-edge-peers-reader) until 2026-12-08; create_before_destroy keeps a
# Role bound through the rename.
resource "kubernetes_role_v1" "tv_relay_peers_reader" {
  metadata {
    name      = "tv-relay-peers-reader"
    namespace = local.tv_namespace
  }
  rule {
    api_groups = ["discovery.k8s.io"]
    resources  = ["endpointslices"]
    verbs      = ["get", "list", "watch"]
  }
  lifecycle {
    create_before_destroy = true
  }
}

moved {
  from = kubernetes_role_v1.tv_edge_peers_reader
  to   = kubernetes_role_v1.tv_relay_peers_reader
}

# Media Jobs: Control starts and adopts Jobs in this namespace and reads its
# own pod (typescript.tf, binding tv-control-jobs). Named for the Python
# Worker (tv-worker-media-jobs) until 2026-12-08.
resource "kubernetes_role_v1" "tv_control_media_jobs" {
  metadata {
    name      = "tv-control-media-jobs"
    namespace = local.tv_namespace
  }
  lifecycle {
    create_before_destroy = true
  }
  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["create", "get", "list", "delete"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get"]
  }
}

moved {
  from = kubernetes_role_v1.tv_worker_media_jobs
  to   = kubernetes_role_v1.tv_control_media_jobs
}


# The per-site Anubis instance was folded into the shared one in
# stacks/turnstile-gate on 2026-10-16; see docs/plans/2026-10-16-turnstile-sitewide-design.md.

# The hosts that serve the app. tv is the product's only host since 2026-10-30
# (tv ADR-0053: the TV app comes first and F1 is one section of it).
# f1.viktorbarzin.me serves nothing itself any more: f1-redirect.tf sends every
# request on it to the same path on tv. The ingresses below stay keyed by host
# so the main ingress and its three carve-outs (/admin/login here, /pair in
# tv-pairing.tf, /tracker in wt-tracker.tf) keep their state addresses.
locals {
  app_hosts = toset(["tv"])
  # The host that carries the one homepage tile.
  app_primary_host = "tv"
}

# The single Authentik-gated path. Everything else on the app hosts is
# public and Anubis-fronted; this one route exists so a browser can prove who it
# is once, by top-level navigation, which is the case forward-auth handles. The
# app reads X-authentik-groups here and nowhere else, and exchanges it for a
# cookie it signed itself.
#
# Same host as the public ingress, so a longer path prefix wins in Traefik and
# the session cookie lands on the origin the SPA is already using. Points at the
# app directly rather than through Anubis: a proof-of-work challenge in front of
# a login redirect would only get in the way, and Authentik is the stronger gate.
module "ingress_admin_login" {
  for_each     = local.app_hosts
  source       = "../../modules/kubernetes/ingress_factory"
  auth         = "required"
  host         = each.key
  name         = "${each.key}-admin-login"
  ingress_path = ["/admin/login"]
  namespace    = kubernetes_namespace.tv.metadata[0].name
  # The TypeScript Gateway since 2026-12-08.
  service_name = kubernetes_service_v1.tv_ts["gateway"].metadata[0].name
  port         = 80
  # The public ingress owns the DNS record and the uptime monitor for this
  # host; this is a path carve-out on the same name.
  dns_type         = "none"
  homepage_enabled = false
  tls_secret_name  = var.tls_secret_name
  anti_ai_scraping = false
  # Members reach the login path. Home Server Admins and authentik Admins pass
  # regardless under ADR-0023's break-glass rule, which is who we want anyway;
  # the app checks the group again before issuing a session.
  allowed_groups = ["Home Server Admins"]

  # Same proof header /pair carries, for the same reason: forward-auth says who
  # a visitor is, not that they came through the front door. See
  # ingress-proof.tf.
  extra_middlewares = ["tv-ingress-proof@kubernetescrd"]
}

module "ingress" {
  for_each = local.app_hosts
  source   = "../../modules/kubernetes/ingress_factory"
  auth     = "none" # Anubis-fronted; PoW challenge gates bots, no Authentik
  # CUT OVER 2026-09-10. "proxied" removes the explicit A and AAAA records, so
  # the host falls through to the zone-wide `*` CNAME into the cloudflared
  # tunnel (ADR-0021) and no per-name record is created. Reverting is the same
  # one line back to "non-proxied".
  #
  # Done for EDGE CACHING, not only to hide the origin: one live viewer costs
  # 4.55 Mbit/s against a measured 32.0 Mbit/s of origin egress through the
  # tunnel, so about seven concurrent origin pulls fill it. Because the edge
  # caches per colo, that is seven COLOS rather than seven people. The house
  # line itself is not the limit: 148.7 Mbit/s up, averaged over 696 speedtest
  # runs in the 30 days to 2026-09-19 (min 107, max 152). This comment used to
  # say 15.06 Mbit/s and three viewers; that came from one client pulling one
  # object at a time, which measures a single TCP stream and not the line.
  # stacks/cloudflared/modules/cloudflared/cache_rules.tf has the concurrent re-measurement and the reasoning,
  # along with the Cache Rules and the accepted terms risk. Rate limiting is
  # per client behind the tunnel: tv uses its own looser limiter, keyed on
  # X-Client-Prefix (see below).
  #
  # tv is a proxied name on that `*` CNAME, so it has no record of its own.
  # f1 still resolves through the same wildcard after its cutover to a
  # redirect (stacks/cloudflared/modules/cloudflared/redirect_rules.tf), which is what lets the Cloudflare redirect rule
  # see its requests.
  dns_type  = "proxied"
  namespace = kubernetes_namespace.tv.metadata[0].name
  name      = each.key
  # Straight to the backend since the 2026-10-16 fold: the strict Turnstile gate
  # and the shared Anubis (stacks/turnstile-gate) do the bot check.
  # The TypeScript Gateway since the Python server was turned off
  # (2026-12-08): it gets every path no other route names.
  service_name     = kubernetes_service_v1.tv_ts["gateway"].metadata[0].name
  port             = 80
  turnstile_strict = true
  # real-ip is auto-attached by ingress_factory because the gate is on. It sets
  # X-Real-Ip, which the Turnstile gate reads, and X-Client-Prefix, which the
  # rate limiter below keys on.
  # Both hosts are Cloudflare-proxied through the tunnel (see dns_type above),
  # so the TCP peer is the cloudflared pod and real-ip is what recovers the
  # client address.
  tls_secret_name  = var.tls_secret_name
  anti_ai_scraping = false
  # Video rate limiting, not page-load rate limiting. The shared `rate-limit`
  # (10/s, burst 50 per client) is detached and `traefik-f1-rate-limit`
  # (200/s, burst 2000) attached in its place. Both key on X-Client-Prefix:
  # the client's IPv4 address, or its IPv6 /64. Why video needs the looser
  # ceiling, and the ordering constraint, are in
  # stacks/traefik/modules/traefik/middleware.tf next to the resource. extra_middlewares are appended LAST by the factory,
  # which puts this after the auto-attached real-ip, so X-Client-Prefix is
  # already stamped when the limiter reads it.
  skip_default_rate_limit = true
  extra_middlewares = [
    "traefik-x402@kubernetescrd",
    "traefik-f1-rate-limit@kubernetescrd",
  ]
  # One app, one tile: the homepage shows it once, as "TV", launching tv.
  # The href comes from the factory's default (https://<host>).
  homepage_enabled = each.key == local.app_primary_host
  extra_annotations = each.key == local.app_primary_host ? {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "TV"
    "gethomepage.dev/description"  = "TV channels, with a Formula 1 section"
    "gethomepage.dev/icon"         = "mdi-television-classic"
    "gethomepage.dev/group"        = "Media & Entertainment"
    "gethomepage.dev/pod-selector" = ""
  } : {}
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z

# rightsizing reconcile 2026-06-29: re-trigger CI apply (memory limit committed in batch 2/3 but #427 was killed mid-apply; local apply blocked on stale backend-init).
