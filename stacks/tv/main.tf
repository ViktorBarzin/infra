variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }
variable "redis_host" { type = string }
variable "discord_f1_guild_id" { type = string }
variable "discord_f1_channel_ids" { type = string }

# Image tag of ghcr.io/viktorbarzin/tv. The app lives in its own repo
# (viktor/tv, extracted 2026-06-04 as f1-stream). Its release builds and
# pushes `latest` and `<8-char sha>`, then drives each rollout with
# `kubectl set image`, so after the first apply the running tag is managed
# outside Terraform (see CI_SETS_IMAGE below) and this value no longer matters.
#
# PINNED FOR THE FIRST APPLY (f1-stream plan 2026-11-01-tv-rebrand, review
# finding 19). This stack's first apply creates every Deployment, and the
# image it names is the one they start on. Before infra branch
# wizard/tv-cutover lands, set the default below to the first 8 characters of
# the tv release commit whose image is already on ghcr (the release step pushes
# tv:<sha>; check with `docker manifest inspect ghcr.io/viktorbarzin/tv:<sha>`).
# The validation refuses the placeholder and `latest`, so a missing pin stops
# the plan instead of starting the pods on an unknown build.
variable "image_tag" {
  type    = string
  default = "4afd47a4"
  validation {
    condition     = can(regex("^[0-9a-f]{8,40}$", var.image_tag))
    error_message = "image_tag must be the tv release commit sha (8 to 40 hex characters), not a placeholder or latest. See the comment above this variable."
  }
}

resource "kubernetes_namespace" "tv" {
  metadata {
    name = "tv"
    labels = {
      "istio-injection" : "disabled"
      tier                                    = local.tiers.aux
      "chrome-service.viktorbarzin.me/client" = "true"
      # Opt out of the Kyverno-generated tier-4-aux quota (requests.memory
      # 3Gi); the namespace quota below replaces it. See that resource.
      "resource-governance/custom-quota" = "true"
    }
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

# ---------------------------------------------------------------------------
# The app runs as three Roles from one image (ADR-0029 in the tv repo,
# "Rollouts never stall a playing stream"). The ROLE env picks what a pod does:
#
#   tv-edge               2 replicas, no GPU. The site, the API, /proxy,
#                         /relay and replays; the `tv` Service selects these.
#   tv-transcoder         1 replica on the GPU. Live quality ladders; Edges
#                         start sessions through the tv-transcoder Service.
#   tv-worker             1 replica on the GPU. Scheduler, extraction,
#                         scrapes, replay ladders and Early copies, and the
#                         only Role that writes /data.
#
# Before ADR-0029 this was one Deployment rolled with no surge. Two pods of
# that shape needed more gpumem than k8s-node1 had free, and its stream cache,
# token refresh and report-dead maps were per-process, so a second pod would
# have disagreed with the first. Every deploy took the site down for a cold
# start, which is why the deploy pipeline held off during sessions.
#
# The split removes both reasons. Edges hold no GPU seat and keep shared state
# in Redis, so they roll one at a time with a surge pod: the new Edge is Ready
# before an old one leaves, the old one drains (preStop sends SIGUSR1, which
# makes readiness 503 and closes keep-alives, then uvicorn's graceful shutdown
# lets in-flight responses finish), and the PDB keeps one serving through a
# node drain. The Transcoder also rolls with a surge pod (see the GPU seat note
# below) and hands its live sessions to the new pod in its preStop before it
# exits, so a ladder viewer keeps its picture. The Worker is Recreate: viewers
# keep playing from the Edges while it restarts, and only new extraction and
# replay work waits for it.
#
# ROLE unset means `all`, the monolith, so the same image still runs under a
# single Deployment; rolling this file back to that shape relies on it.
#
# GPU seats on k8s-node1 (advertises 15000 gpumem): 12148 declared on
# 2026-10-11, of which this namespace held 2848. Steady state with the split is
# Worker 2000 + Transcoder 1850 = 3850. On 2026-10-16 the node had 13950
# declared, the shared Android emulator's 800 among them, leaving 1050, so a
# Transcoder surge pod needing a second 1850 waited Pending for 27 minutes.
# Recreate was tried for a day (2026-10-16, de510086d) and cost transcoded
# viewers 25 to 60 s without a picture on every deploy.
#
# Since 2026-10-17 the emulator yields to deploys (Viktor's decision): the
# deploy pipeline (.woodpecker/deploy.yml in the tv repo) scales the
# android-emulator Deployment to 0 and waits for its pod to leave before it
# rolls the Transcoder, and does not wake it again; the emulator's gate wakes
# it on the next visit. With the emulator asleep the node is at 13150, and the
# surge pod brings it to 15000, the whole budget, for the length of a
# handover. Any other new GPU tenant leaves the surge pod Pending; the old
# Transcoder keeps serving and the pipeline rolls the remaining Roles and
# fails the run.
#
# Since 2026-11-30 the Transcoder's seat is 2400 and claude-memory's 1600
# (was 2500). Declared with the emulator awake: 13,100 of 15,000, so the
# surge pod fits once the emulator sleeps (1,900 + 800 free). The
# Transcoder also runs at gpu-workload-first, so if a parked tenant came
# back and the budget is short, the scheduler evicts a lower-priority GPU
# pod (the emulator first) instead of leaving the surge pod Pending.
#
# Two other things roll the Transcoder without that pipeline: Reloader, when
# tv-secrets changes (its ExternalSecret refreshes hourly), and a
# Terraform apply that changes the pod template (this resource waits for the
# rollout, 10 minutes by default). For those the emulator's gate watches: the
# Transcoder pod carries the label android-emulator-yields-to=gpu-seat, and
# when such a pod waits Pending on Insufficient viktorbarzin.me/gpumem the
# gate scales the emulator to 0 within about 10 s and holds off waking it
# until the pod has scheduled, for at most 15 minutes per pod (infra
# stacks/android-emulator/gate.py). The Worker is Recreate, so its seat never
# doubles, but the emulator can take the freed seat before the new Worker
# schedules, so the Worker pod carries the same label (2026-10-18). Shrinking
# the Transcoder seat so two fit without the emulator's 800 is not an option:
# the card peaked at 14494 MiB used in the week to 2026-10-16, and one
# monolith pod used up to 1809 MiB.
# ---------------------------------------------------------------------------

locals {
  tv_image = "ghcr.io/viktorbarzin/tv:${var.image_tag}"

  # Plain env shared by the Edge and the Worker, which both run backend
  # features. Kept as an ORDERED LIST, never a map: Kubernetes expands $(VAR)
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
  # In-cluster addresses the Roles use to reach each other.
  tv_edge_url       = "http://${kubernetes_service.tv.metadata[0].name}.${local.tv_namespace}.svc.cluster.local"
  tv_worker_url     = "http://${kubernetes_service_v1.tv_worker.metadata[0].name}.${local.tv_namespace}.svc.cluster.local"
  tv_transcoder_url = "http://${kubernetes_service_v1.tv_transcoder.metadata[0].name}.${local.tv_namespace}.svc.cluster.local"
}

# Edge: the site, the API, /proxy, /relay and replays. Every viewer byte passes
# through an Edge, so this is the Role a rollout must not interrupt.
resource "kubernetes_deployment_v1" "tv_edge" {
  depends_on = [kubernetes_manifest.redis_external_secret]
  metadata {
    name      = "tv-edge"
    namespace = local.tv_namespace
    labels = {
      app  = "tv"
      role = "edge"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    # 0 since Python was turned off (typescript.tf, python_edge).
    replicas = local.python_edge ? 2 : 0
    # A new Edge must be Ready, and stay Ready for 10s, before an old one is
    # taken out; with max_unavailable 0 two Edges serve throughout a rollout.
    min_ready_seconds = 10
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = 1
        max_unavailable = 0
      }
    }
    selector {
      match_labels = {
        app  = "tv"
        role = "edge"
      }
    }
    template {
      metadata {
        labels = {
          app  = "tv"
          role = "edge"
        }
      }
      spec {
        # preStop 10s + uvicorn graceful shutdown 45s + about 10s of lifespan
        # shutdown + 5s margin. 45s is above Traefik's p99.9 request time of
        # 29s, so a TV's segment load in flight at SIGTERM finishes.
        termination_grace_period_seconds = 70
        # Its own account, so the Edge can list the tv-edge-peers
        # EndpointSlices (the Role below) to find the Ready Edges.
        service_account_name            = kubernetes_service_account_v1.tv_edge.metadata[0].name
        automount_service_account_token = true
        # The two Edges of one revision on different nodes, so losing a node
        # leaves one serving. A spread per revision (pod-template-hash) rather
        # than required anti-affinity: anti-affinity also counts the old
        # Edges that are draining, so a rollout would need a fourth untainted
        # node for its second surge pod, and only node2-5 qualify. Old and new
        # Edges may share a node for the length of a rollout.
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "DoNotSchedule"
          match_label_keys   = ["pod-template-hash"]
          label_selector {
            match_labels = {
              app  = "tv"
              role = "edge"
            }
          }
        }
        container {
          # deploy.yml in the tv repo sets the image by this name.
          name  = "tv"
          image = local.tv_image
          port {
            container_port = 8000
          }
          # No Edge-only process has been measured yet: the monolith's
          # 1.3-1.5 GiB working set included ffmpeg and extraction, which the
          # Edge does not run. 384Mi is a first guess and 1536Mi leaves room to
          # find out; revisit after a week of data. No CPU limit (Kyverno
          # strip-cpu-limits removes one at admission anyway) and no GPU.
          # 2Gi since 2026-11-09 (tv ADR 2026-11-09-presses-open-from-a-
          # server-preload): the Upstream reader's copy goes from 384 to 768
          # MiB so Server preloads fit beside the ordinary copy. The 7-day
          # working-set peak before the change was 984 MiB.
          # 3Gi and a 1Gi request since 2026-12-02: Edges were OOM-killed at
          # the evening peak on 11-26, 11-29 and twice on 12-02 (both at once
          # at 20:14 UTC). Outside the copy the process reached 1.0-1.1 GiB,
          # so copy plus the rest passed 2Gi. The request is what an Edge
          # holds at rest, so the scheduler stops packing them as 384Mi pods.
          resources {
            requests = {
              cpu    = "100m"
              memory = "1Gi"
            }
            limits = {
              memory = "3Gi"
            }
          }
          # Ready once one read of the shared stream cache in Redis has
          # answered (or, after 20s of failed reads, once /data's copy loads),
          # and latched after that, so a Redis blip cannot take both Edges out
          # of the Service at once. 503 while draining. Fast period and a short
          # failure count because the drain must leave the endpoints quickly.
          #
          # NO LIVENESS PROBE, as before the split. A liveness probe that
          # misfires kills a working pod. Measured over 30 days to
          # 2026-09-13, 177 distinct f1-stream pods reported a maximum
          # container restart count of 0, so a hung process is not a failure
          # this service has produced.
          readiness_probe {
            http_get {
              path = "/health/ready"
              port = 8000
            }
            initial_delay_seconds = 2
            period_seconds        = 2
            timeout_seconds       = 2
            failure_threshold     = 3
            success_threshold     = 1
          }
          lifecycle {
            pre_stop {
              # SIGUSR1 starts the app's drain: readiness answers 503 and
              # responses carry Connection: close, so Anubis's keep-alives
              # redial to another Edge. The sleep covers the endpoint
              # leaving kube-proxy and Traefik before SIGTERM.
              exec {
                command = ["/bin/sh", "-c", "kill -USR1 1; sleep 10"]
              }
            }
          }
          # This pod's own address, for the one env var below that cannot use
          # the Service. Declared BEFORE it, because Kubernetes expands
          # $(VAR) only against env entries that come earlier in the list.
          env {
            name = "POD_IP"
            value_from {
              field_ref {
                field_path = "status.podIP"
              }
            }
          }
          # The embed proxy (this pod's /embed?url=…) must be reachable from
          # the remote chrome-service pod. Default 127.0.0.1 only works for
          # in-process Chromium, so the remote browser needs a routable
          # address.
          #
          # The pod IP rather than the ClusterIP service, changed 2026-09-18
          # from the live streaming audit. Routing through
          # tv.tv.svc.cluster.local closes a loop on every cold start:
          # the Service only carries endpoints for a READY pod, readiness is
          # /health/ready, and reaching ready involves the verification that
          # has to call back through this address. So the first verification
          # of a pod's life dials a Service that does not yet list it.
          # Measured 16 of 16 boots. The downward API address skips the
          # Service entirely and is reachable from the chrome-service pod the
          # moment the container has an IP.
          #
          # On the Edge since ADR-0029 because re-verify of watched streams
          # runs on one Edge at a time under a Redis lease.
          env {
            name  = "PLAYBACK_VERIFY_PROXY_BASE"
            value = "http://$(POD_IP):8000"
          }
          env {
            name  = "ROLE"
            value = "edge"
          }
          # The Upstream reader's in-memory copy cap (tv/upstream_copy.py,
          # default 384). Raised for Server preloads, which are never evicted
          # to make room for other segments.
          env {
            name  = "UPSTREAM_COPY_MAX_MB"
            value = "768"
          }
          # Read by the uvicorn CLI (UVICORN_* env). See the grace period.
          env {
            name  = "UVICORN_TIMEOUT_GRACEFUL_SHUTDOWN"
            value = "45"
          }
          # The Legacy API's last Python release since the cut-over (tv plan step 6, stage B, 2026-12-07)
          # (tv/roles.py, TV_SERVE_ONLY): the Edges keep every route but run
          # only the read syncs and their own delivery flush, and never take
          # the Edge lease. The TypeScript Roles (typescript.tf) run the jobs.
          env {
            name  = "TV_SERVE_ONLY"
            value = "1"
          }
          # Replay mutations, Early-copy playlists and the other routes that
          # start work or write /data are forwarded here. Since the cut-over
          # the Python Worker runs no pod, so tv-worker has no endpoints and
          # the Edge answers those Legacy routes 503 with Retry-After
          # (tv/worker_forward.py). TypeScript Control serves the same work as
          # contract calls only (tv roles.md Q3).
          env {
            name  = "WORKER_URL"
            value = local.tv_worker_url
          }
          # Where an Edge asks for a live quality ladder: the TypeScript
          # Transcoder since the cut-over (same /internal/transcode/* routes
          # and the same session registry in Redis). Reads of a running
          # session go to the owning Transcoder's pod IP from Redis.
          env {
            name  = "TRANSCODER_URL"
            value = local.ts_transcoder_url
          }
          # The base the Transcoder's ffmpeg reads the source through: the
          # in-cluster Relay Service, which serves the video path since the
          # cut-over, rather than Cloudflare and Anubis.
          env {
            name  = "TRANSCODE_SOURCE_BASE"
            value = local.ts_relay_url
          }
          # Share-link thumbnails are a regenerable cache, so each Edge keeps
          # its own outside the read-only /data.
          env {
            name  = "SHARE_THUMBNAIL_DIR"
            value = "/tmp/share-thumbs"
          }
          # Proves to the app that a request came through the ingress rather
          # than straight at a pod. From the tv-ingress-proof Secret in
          # ingress-proof.tf rather than tv-secrets: the Middleware
          # there reads the same random_password, so there is nothing for
          # Vault or an ExternalSecret to add. A Secret reference rather than
          # a literal value, because anything that may list pods in this
          # namespace (the Android emulator's gate does) reads literal env.
          #
          # Set on every Role, not only the Edges that the ingress reaches.
          # Unset, the app trusts Authentik headers from anything that can
          # reach it, and this namespace has no NetworkPolicy, so a Worker or
          # Transcoder without it would mint an admin session for any pod in
          # the cluster.
          env {
            name = "INGRESS_PROOF_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.ingress_proof.metadata[0].name
                key  = "proof"
              }
            }
          }
          dynamic "env" {
            for_each = local.tv_env_values
            content {
              name  = env.value.name
              value = env.value.value
            }
          }
          dynamic "env" {
            for_each = local.tv_env_secrets
            content {
              name = env.value.name
              value_from {
                secret_key_ref {
                  name     = env.value.secret
                  key      = env.value.key
                  optional = env.value.optional
                }
              }
            }
          }
          # Last, so adding it appends to the env list rather than shifting it.
          # One upstream reader per Feed (ADR-0045 in the tv repo).
          # Each upstream URL is owned by one Ready Edge, found through this
          # headless Service; the other Edge asks the owner on POD_IP:8000.
          env {
            name  = "EDGE_PEERS_DNS"
            value = "${kubernetes_service_v1.tv_edge_peers.metadata[0].name}.${kubernetes_namespace.tv.metadata[0].name}.svc.cluster.local"
          }
          # The website's own GlitchTip DSN (telemetry.tf), public: the Edge
          # serves the HTML shell, which hands it to the browser.
          env {
            name = "SENTRY_BROWSER_DSN"
            value_from {
              secret_key_ref {
                name     = "tv-browser-telemetry"
                key      = "dsn"
                optional = true
              }
            }
          }
          volume_mount {
            name       = "viewing-db"
            mount_path = "/secrets/viewing-db"
            read_only  = true
          }
          # Read-only: only the Worker writes /data (ADR-0029). A write from
          # an Edge fails with EROFS on its request path, which is how a
          # missed write shows up instead of two pods racing on one file.
          volume_mount {
            name       = "data"
            mount_path = "/data"
            read_only  = true
          }
          # Read-only: qBittorrent owns these files, we only stream them out.
          volume_mount {
            name       = "replay-cache"
            mount_path = "/replay-cache"
            read_only  = true
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_data.claim_name
            read_only  = true
          }
        }
        # optional so the pod starts before the ExternalSecret has synced; the
        # app treats a missing password file as "record nothing".
        volume {
          name = "viewing-db"
          secret {
            secret_name = "tv-viewing-db"
            optional    = true
          }
        }
        volume {
          name = "replay-cache"
          persistent_volume_claim {
            claim_name = module.nfs_replay_cache.claim_name
          }
        }
        # Pull the (private) Forgejo-registry image. Kyverno syncs
        # registry-credentials into every namespace.
        image_pull_secrets {
          name = "registry-credentials"
        }
        # Private ghcr image (ADR-0002 off-infra builds) — cloned into this
        # namespace by the kyverno sync-ghcr-credentials allowlist policy.
        image_pull_secrets {
          name = "ghcr-credentials"
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

# Transcoder: live quality ladders on the GPU. Edges start a session through
# the tv-transcoder Service and read its playlist and segments from the owning
# pod's IP, which the session record in Redis names. Segments stay in this
# pod's memory, as before the split.
resource "kubernetes_deployment_v1" "tv_transcoder" {
  depends_on = [kubernetes_manifest.redis_external_secret]
  metadata {
    name      = "tv-transcoder"
    namespace = local.tv_namespace
    labels = {
      app  = "tv"
      role = "transcoder"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    # No pod since the cut-over (tv plan step 6, stage B, 2026-12-07): the TypeScript Transcoder
    # (typescript.tf, tv-transcoder-ts) runs every session. Scaling this to 0
    # ran its preStop handover, which hands live sessions to the other
    # Transcoder in the shared registry (tv roles.md Q6).
    replicas = 0
    # The surge pod takes a second 2400 gpumem seat for the length of a
    # handover, which needs the Android emulator asleep. The deploy pipeline
    # sleeps it first; for a roll from Reloader or Terraform, the emulator's
    # gate sleeps it when it sees the pod label below. See the GPU seat note
    # above the locals.
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = 1
        max_unavailable = 0
      }
    }
    selector {
      match_labels = {
        app  = "tv"
        role = "transcoder"
      }
    }
    template {
      metadata {
        labels = {
          app  = "tv"
          role = "transcoder"
          # The Android emulator's gate puts the emulator to sleep when a pod
          # with this label waits Pending for gpumem (infra
          # stacks/android-emulator/gate.tf, yield-watch Role).
          "android-emulator-yields-to" = "gpu-seat"
        }
      }
      spec {
        # Above the other GPU tenants (gpu-workload, 1,200,000): Viktor,
        # 2026-11-30, "TV is high priority on the GPU". When the gpumem
        # budget is short the scheduler evicts a lower-priority pod to seat
        # this one, the emulator first (it runs at tier-1-cluster). The
        # class is in stacks/kyverno, and the GPU priority rule there leaves
        # it alone.
        priority_class_name = "gpu-workload-first"
        # The preStop handover is bounded at 75s, then uvicorn gets 10s, plus
        # lifespan shutdown and margin.
        termination_grace_period_seconds = 120
        # k8s-node1 carries nvidia.com/gpu=true:NoSchedule so only work that
        # wants the card lands there.
        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
        container {
          # deploy.yml in the tv repo sets the image by this name.
          name  = "tv"
          image = local.tv_image
          port {
            container_port = 8000
          }
          resources {
            requests = {
              cpu    = "200m"
              memory = "512Mi"
            }
            limits = {
              # One GPU slice for NVDEC/NVENC. This pins the pod to k8s-node1.
              "nvidia.com/gpu" = "1"
              # GPU VRAM seat (ADR-0016). Live sessions measured 139-297 MiB
              # each for SDR sources, and TRANSCODE_MAX_SESSIONS is 2 (the warm
              # encoder takes one of those slots). A 2160p HDR live session is
              # inferred at about 1,800 MiB. Viktor chose (2026-10-12) to size
              # the seat for HDR live sessions rather than refuse them: 1850
              # here plus the Worker's 2000 fits the 5,700 this namespace can
              # hold during a surge exactly. If a parked GPU tenant comes back
              # first, the surge pod waits Pending and the old one keeps
              # serving. Measure an HDR session at cutover.
              #
              # 1850 -> 2400 on 2026-11-30 for 4 channel deinterlace sessions
              # (CHANNEL_DEINTERLACE_MAX_SESSIONS below). A channel ladder
              # measured about 458 MiB on 2026-11-03, and the pod peaked at
              # 1,129 MiB over the 30 days to 2026-11-30 with 2. Four ladders
              # and the app come to about 2,000; with both F1 SDR ladders too,
              # about 2,600, and with an HDR live session more. The seat only
              # reserves: the watchdog recycles a pod over its seat only when
              # the card has under 1,536 MiB really free.
              "viktorbarzin.me/gpumem" = "2400"
              # Two encoders at about 360 MB RSS each, the app, and the 256Mi
              # memory emptyDir, which counts against this limit. Raised from
              # 2Gi on 2026-11-01 for the channel deinterlace sessions (up to
              # CHANNEL_DEINTERLACE_MAX_SESSIONS=2 then, 4 since 2026-11-30,
              # tv ADR-0029 amendment) and their own emptyDir below. The pod
              # peaked at 908 MB working set over the 30 days to 2026-11-30. The pod peaked
              # at 706 MB working set in the 21 days to 2026-11-01; a
              # deinterlace session's RSS on the card is not measured yet.
              # Limits at a rollout's peak go from about 13.7Gi to 14.7Gi of
              # the namespace's 16Gi.
              memory = "2560Mi"
            }
          }
          # Ready once Redis has answered and ffmpeg is on PATH; 503 while
          # draining. No liveness probe (see the Edge).
          readiness_probe {
            http_get {
              path = "/health/ready"
              port = 8000
            }
            initial_delay_seconds = 5
            period_seconds        = 5
            timeout_seconds       = 3
            failure_threshold     = 12
            success_threshold     = 1
          }
          lifecycle {
            pre_stop {
              # Hands each live session to the new Transcoder and returns once
              # the new pod has caught up, or after 75s. It runs here rather
              # than on SIGTERM because uvicorn closes its listener at SIGTERM,
              # and the Edges keep reading this pod's IP until the handover.
              # An exec hook talks to localhost and adds no HTTP route that
              # Anubis, which passes every non-GET method, could reach.
              exec {
                command = ["python", "-m", "tv.transcode_handover", "--deadline", "75"]
              }
            }
          }
          # This pod's address and name, written into the Redis session records so
          # the Edges know which pod owns a session. Declared first, as on the Edge.
          env {
            name = "POD_IP"
            value_from {
              field_ref {
                field_path = "status.podIP"
              }
            }
          }
          env {
            name = "POD_NAME"
            value_from {
              field_ref {
                field_path = "metadata.name"
              }
            }
          }
          env {
            name  = "ROLE"
            value = "transcoder"
          }
          # Short: in-flight requests are segment reads, and the handover has
          # already run in the preStop hook.
          env {
            name  = "UVICORN_TIMEOUT_GRACEFUL_SHUTDOWN"
            value = "10"
          }
          env {
            name  = "TRANSCODE_DIR"
            value = "/transcode"
          }
          # Two encoders at ~1.8 cores each is the most this pod may spend.
          env {
            name  = "TRANSCODE_MAX_SESSIONS"
            value = "2"
          }
          # HDR and 10-bit live sources are transcoded, as before the split;
          # the gpumem seat above is sized for them. Set 0 to refuse them
          # (503, and the client plays the source) if the seat must shrink.
          env {
            name  = "TRANSCODE_LIVE_HDR"
            value = "1"
          }
          # Channel ladders (deinterlace, and HEVC or sparse-keyframe Feeds for
          # browsers) running at once, apart from TRANSCODE_MAX_SESSIONS. 2 ->
          # 4 on 2026-11-30: with 2 people watching, both slots were full and
          # Feeds were refused about 120 times an hour each (Viktor asked for
          # more slots). The gpumem seat above is sized for 4.
          env {
            name  = "CHANNEL_DEINTERLACE_MAX_SESSIONS"
            value = "4"
          }
          # Channel deinterlace sessions write their segments here, apart from
          # the F1 ladders' /transcode: a 1080p rung fills a tmpfs several
          # times faster (tv/transcode.py, DEINTERLACE_WINDOW).
          env {
            name  = "CHANNEL_DEINTERLACE_DIR"
            value = "/deinterlace"
          }
          # The warm encoder reads its source through an Edge; loopback no
          # longer reaches one.
          env {
            name  = "WARM_ENCODER_PROXY_BASE"
            value = local.tv_edge_url
          }
          # Signs the source URLs the warm encoder fetches and keys the header
          # the internal /internal/transcode routes require.
          env {
            name = "ADMIN_SESSION_KEY"
            value_from {
              secret_key_ref {
                name = "tv-secrets"
                key  = "admin_session_key"
              }
            }
          }
          # The shared Redis as the ACL user tv (redis_external_secret in
          # main.tf). Not optional: a pod started before ESO has written the
          # keys waits instead of using the app's password-less default.
          env {
            name = "SHARE_REGISTRY_REDIS_URL"
            value_from {
              secret_key_ref {
                name     = "tv-redis"
                key      = "SHARE_REGISTRY_REDIS_URL"
                optional = false
              }
            }
          }
          env {
            name = "CHANNELS_REDIS_URL"
            value_from {
              secret_key_ref {
                name     = "tv-redis"
                key      = "CHANNELS_REDIS_URL"
                optional = false
              }
            }
          }
          # Pinned keys; see tv_env_secrets.
          env {
            name = "URL_SIGNING_KEY"
            value_from {
              secret_key_ref {
                name = "tv-secrets"
                key  = "url_signing_key"
              }
            }
          }
          env {
            name = "FEED_ID_KEY"
            value_from {
              secret_key_ref {
                name = "tv-secrets"
                key  = "feed_id_key"
              }
            }
          }
          env {
            name = "PLAYBACK_REPORT_KEY"
            value_from {
              secret_key_ref {
                name = "tv-secrets"
                key  = "playback_report_key"
              }
            }
          }
          # On every Role; see the Edge.
          env {
            name = "INGRESS_PROOF_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.ingress_proof.metadata[0].name
                key  = "proof"
              }
            }
          }
          volume_mount {
            name       = "transcode"
            mount_path = "/transcode"
          }
          volume_mount {
            name       = "deinterlace"
            mount_path = "/deinterlace"
          }
        }
        # Encoder scratch. Six segments per rung is only a few MB, and it is
        # rewritten constantly — memory-backed keeps that churn off the shared
        # HDD (see the recurring IO-storm work) and guarantees it is discarded
        # with the pod. The size counts against the pod's memory limit.
        volume {
          name = "transcode"
          empty_dir {
            medium     = "Memory"
            size_limit = "256Mi"
          }
        }
        # Channel deinterlace scratch: 8 segments per rung at the 1080p and
        # 540p rungs' peak rates, two sessions, come to about 200 MB during a
        # takeover (tv repo tests/test_channel_deinterlace.py), so four come to
        # about 400 MB. Memory-backed for the same reason as /transcode, and
        # counted against the limit.
        volume {
          name = "deinterlace"
          empty_dir {
            medium     = "Memory"
            size_limit = "512Mi"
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
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

# Worker: scheduler, extraction, scrapes, replay ladders and Early copies, and
# the only Role that writes /data. A singleton: two would run every job twice.
resource "kubernetes_deployment_v1" "tv_worker" {
  depends_on = [kubernetes_manifest.redis_external_secret]
  metadata {
    name      = "tv-worker"
    namespace = local.tv_namespace
    labels = {
      app  = "tv"
      role = "worker"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    # No pod since the cut-over (tv plan step 6, stage B, 2026-12-07): TypeScript Control
    # (typescript.tf, tv-control) runs every job the Worker ran and adopts
    # its Media Jobs by label (tv roles.md Q6). See WORKER_URL on the Edge.
    replicas = 0
    # Recreate, so the old Worker has stopped before the new one starts: no
    # two schedulers, no two writers of /data, and no second Worker gpumem seat,
    # which node1 does not have. Viewers keep playing from the Edges while it
    # restarts; the stream cache in Redis stays fresh through the Edge-leased
    # re-verify.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app  = "tv"
        role = "worker"
      }
    }
    template {
      metadata {
        labels = {
          app  = "tv"
          role = "worker"
          # The Android emulator's gate puts the emulator to sleep when a pod
          # with this label waits Pending for gpumem (infra
          # stacks/android-emulator/gate.tf, yield-watch Role). Recreate frees
          # the old Worker's 2000 first, but the emulator can take part of it
          # in the gap (Viktor, 2026-10-18).
          "android-emulator-yields-to" = "gpu-seat"
        }
      }
      spec {
        # Its own account, which may start and delete the replay remux Jobs
        # (tv_worker_media_jobs below).
        service_account_name            = kubernetes_service_account_v1.tv_worker.metadata[0].name
        automount_service_account_token = true
        # uvicorn's 30s graceful shutdown plus lifespan shutdown and margin.
        termination_grace_period_seconds = 60
        # k8s-node1 carries nvidia.com/gpu=true:NoSchedule so only work that
        # wants the card lands there.
        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
        container {
          # deploy.yml in the tv repo sets the image by this name.
          name  = "tv"
          image = local.tv_image
          port {
            container_port = 8000
          }
          # Sizing history, carried over from the single Deployment, which ran
          # everything the Worker runs plus the live transcodes and serving.
          #
          # Right-sized 2026-06-05: was 1Gi (bundled-Chromium era). The image is
          # now CDP-only (verifier drives the remote chrome-service), so actual
          # usage is ~116Mi and the VPA upperBound (incl. live races) is ~185Mi.
          # 256Mi = upperBound x ~1.3 (bursty); requests=limits per convention.
          #
          # Raised 2026-08-10 (384Mi -> 512Mi). The pod is TWO processes, and the
          # 2026-06 sizing only accounted for uvicorn. Playwright's bundled Node
          # driver is a second long-lived process that reached ~316MB while
          # uvicorn sat at ~61MB, i.e. ~377MB against a 384Mi ceiling -- about
          # 7MB of headroom, so any growth OOMKilled the pod (9 restarts on
          # 2026-08-10, exit 137, hourly). The driver leak itself is fixed in
          # f1-stream (independent page/context close + driver recycled every
          # PLAYBACK_VERIFY_RECYCLE_AFTER verifies), which should hold steady
          # state near ~200Mi; this ceiling is deliberately above the historical
          # ~377MB peak so a regression still shows up as an OOM rather than
          # being absorbed silently.
          #
          # Raised 2026-08-23 for the server-side quality ladder, which is the
          # Transcoder's job since ADR-0029. Measured on the real stream, 30s of
          # video costs ~54s of CPU (~1.8 cores) and ~360MB RSS per encoder.
          #
          # No CPU limit: Kyverno's strip-cpu-limits removes one at admission.
          resources {
            limits = {
              # No graphics card since 2026-11-08 (tv ADR
              # 2026-11-08-replay-gpu-work-runs-as-jobs). The replay ladder builds and
              # Early copies run as Kubernetes Jobs that each declare the 2000 gpumem
              # this pod declared before, one at a time (tv/f1/replays/jobs.py), so a
              # release no longer restarts them and node1's budget is unchanged. The
              # sizing history of the seat is in this file's git history.
              # 2Gi -> 4Gi on 2026-09-27: a 4K HDR replay ladder build was
              # OOM-killed at 99% after ~4.5 h. Measured on a 2-minute excerpt,
              # the HDR ladder's ffmpeg alone peaks at 1405 MiB RSS, and it shares
              # this container with the app (7-day working-set peak 1532 MiB).
              # 4Gi -> 1536Mi on 2026-11-08: the 4Gi was for the HDR ladder's ffmpeg
              # (1405 MiB RSS), which now runs in its own Job. 3-day working-set peak
              # without it: 224 MiB. Lowered so the namespace quota (16Gi of limits)
              # fits a card Job (3Gi), a remux Job and the Transcoder's surge pod.
              memory = "1536Mi"
            }
            requests = {
              cpu = "100m"
              # 1Gi -> 512Mi with the limit above.
              memory = "512Mi"
            }
          }
          # Ready once the scheduler has started and the stream store has
          # loaded (from Redis, or seeded from /data); 503 while draining. It
          # no longer waits for a first extraction, because the Edges keep
          # serving the cached streams meanwhile. 120 failures x 5s gives a
          # slow start ten minutes, the deploy pipeline's wait. No liveness
          # probe (see the Edge).
          readiness_probe {
            http_get {
              path = "/health/ready"
              port = 8000
            }
            initial_delay_seconds = 5
            period_seconds        = 5
            timeout_seconds       = 3
            failure_threshold     = 120
            success_threshold     = 1
          }
          # This pod's own address, for the one env var below that cannot use
          # the Service. Declared BEFORE it, because Kubernetes expands
          # $(VAR) only against env entries that come earlier in the list.
          env {
            name = "POD_IP"
            value_from {
              field_ref {
                field_path = "status.podIP"
              }
            }
          }
          # The embed proxy (this pod's /embed?url=…) must be reachable from
          # the remote chrome-service pod. Default 127.0.0.1 only works for
          # in-process Chromium, so the remote browser needs a routable
          # address.
          #
          # The pod IP rather than the ClusterIP service, changed 2026-09-18
          # from the live streaming audit. Routing through
          # tv.tv.svc.cluster.local closes a loop on every cold start:
          # the Service only carries endpoints for a READY pod, readiness is
          # /health/ready, and reaching ready involves the verification that
          # has to call back through this address. So the first verification
          # of a pod's life dials a Service that does not yet list it.
          # Measured 16 of 16 boots. The downward API address skips the
          # Service entirely and is reachable from the chrome-service pod the
          # moment the container has an IP.
          env {
            name  = "PLAYBACK_VERIFY_PROXY_BASE"
            value = "http://$(POD_IP):8000"
          }
          env {
            name  = "ROLE"
            value = "worker"
          }
          # Run the replay ladder builds and Early copies as card Jobs, since
          # this pod no longer has a card of its own (see resources above).
          env {
            name  = "TV_GPU_JOBS"
            value = "1"
          }
          env {
            name  = "UVICORN_TIMEOUT_GRACEFUL_SHUTDOWN"
            value = "30"
          }
          # On every Role; see the Edge.
          env {
            name = "INGRESS_PROOF_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.ingress_proof.metadata[0].name
                key  = "proof"
              }
            }
          }
          dynamic "env" {
            for_each = local.tv_env_values
            content {
              name  = env.value.name
              value = env.value.value
            }
          }
          dynamic "env" {
            for_each = local.tv_env_secrets
            content {
              name = env.value.name
              value_from {
                secret_key_ref {
                  name     = env.value.secret
                  key      = env.value.key
                  optional = env.value.optional
                }
              }
            }
          }
          # After the shared env, so adding these appended to the live list
          # rather than shifting every entry after them.
          #
          # The daily source probe (tv plan 2026-11-01-f1-channels-build,
          # tv/source_probe.py, Placement worker, 06:00 UTC) asks each dormant
          # extractor's upstream whether it answers in the shape the extractor
          # reads, and files one `broken` + `channel-source` issue titled
          # `<site> answers again [source-site: <site>]` when one starts to.
          # That issue dispatches source-fixer. It files only with
          # SOURCE_PROBE_FILE=1, so a laptop or the monolith only logs.
          # It files with the Watcher's filing code and so reads the
          # Watcher's names: the repo, and the `viktor` token from
          # tv-guard-secrets (watcher.tf), which is not the fixer's bot actor,
          # so the webhook dispatches the issue. optional, so the pod starts
          # before the ExternalSecret syncs; the probe then logs instead.
          env {
            name  = "SOURCE_PROBE_FILE"
            value = "1"
          }
          env {
            name  = "WATCHER_ISSUE_REPO"
            value = "viktor/infra"
          }
          env {
            name = "WATCHER_FORGEJO_TOKEN"
            value_from {
              secret_key_ref {
                name     = "tv-guard-secrets"
                key      = "forgejo_token"
                optional = true
              }
            }
          }
          env {
            name = "WATCHER_SLACK_WEBHOOK"
            value_from {
              secret_key_ref {
                name     = "tv-guard-secrets"
                key      = "slack_webhook"
                optional = true
              }
            }
          }
          volume_mount {
            name       = "viewing-db"
            mount_path = "/secrets/viewing-db"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          # Writable on the Worker only: qBittorrent owns the torrents here, and
          # the Worker writes direct releases (file-host downloads) under
          # direct/ beside them (tv ADR-0052). Every other Role streams
          # from this volume read-only.
          volume_mount {
            name       = "replay-cache"
            mount_path = "/replay-cache"
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_data.claim_name
          }
        }
        # optional so the pod starts before the ExternalSecret has synced; the
        # app treats a missing password file as "record nothing".
        volume {
          name = "viewing-db"
          secret {
            secret_name = "tv-viewing-db"
            optional    = true
          }
        }
        volume {
          name = "replay-cache"
          persistent_volume_claim {
            claim_name = module.nfs_replay_cache.claim_name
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
  # The first start after the cutover may seed the shared stream store from
  # /data and pull the image onto node1.
  timeouts {
    create = "20m"
    update = "20m"
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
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

# The public Service: Anubis, the /admin/login and /pair carve-out ingresses
# and the Watcher all address `tv`, and every one of them wants an Edge.
# The name stays; since ADR-0029 the selector picks Edges only.
resource "kubernetes_service" "tv" {
  metadata {
    name      = "tv"
    namespace = kubernetes_namespace.tv.metadata[0].name
    labels = {
      "app" = "tv"
    }
    # The 60 s header timeout above, for every ingress whose backend is this
    # Service. Traefik reads service.* annotations from the Service, not the
    # Ingress. Ref format is <namespace>-<name>@kubernetescrd.
    annotations = {
      "traefik.ingress.kubernetes.io/service.serverstransport" = "tv-tv-press@kubernetescrd"
    }
  }

  spec {
    selector = {
      app  = "tv"
      role = "edge"
    }
    port {
      port        = "80"
      target_port = "8000"
    }
  }

  depends_on = [kubernetes_manifest.tv_press_transport]
}

# The Ready Edges, for the Edges themselves (ADR-0045 in the tv repo).
# Each Edge lists this Service's EndpointSlices through the Kubernetes API
# (the tv-edge account and Role below), hashes an upstream URL over the
# Ready endpoints to find the one Edge that fetches it, and reads the URL
# itself if that Edge does not answer. A draining Edge leaves the slices as
# soon as its readiness turns 503. The DNS answer of this headless Service is
# only the Edges' fallback: cluster DNS served exited Edges for up to an hour
# on 2026-10-16, so an Edge also sets aside for 30 s any peer that does not
# answer or cannot prove it is an Edge.
resource "kubernetes_service_v1" "tv_edge_peers" {
  metadata {
    name      = "tv-edge-peers"
    namespace = kubernetes_namespace.tv.metadata[0].name
    labels = {
      app  = "tv"
      role = "edge"
    }
  }

  spec {
    cluster_ip = "None"
    selector = {
      app  = "tv"
      role = "edge"
    }
    port {
      name        = "http"
      port        = 8000
      target_port = 8000
    }
  }
}

# The Edges' account: read-only on the EndpointSlices of this namespace, and
# nothing else, so an Edge can see which Edges are Ready (tv_edge_peers above).
resource "kubernetes_service_account_v1" "tv_edge" {
  metadata {
    name      = "tv-edge"
    namespace = local.tv_namespace
  }
  automount_service_account_token = true
}

resource "kubernetes_role_v1" "tv_edge_peers_reader" {
  metadata {
    name      = "tv-edge-peers-reader"
    namespace = local.tv_namespace
  }
  rule {
    api_groups = ["discovery.k8s.io"]
    resources  = ["endpointslices"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_role_binding_v1" "tv_edge_peers_reader" {
  metadata {
    name      = "tv-edge-peers-reader"
    namespace = local.tv_namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.tv_edge_peers_reader.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.tv_edge.metadata[0].name
    namespace = local.tv_namespace
  }
}

# The Worker's account. It runs each replay remux as a Kubernetes Job, so a
# release of the Worker no longer kills a remux halfway and starts it again
# from zero (tv repo, tv/media_jobs.py): over the 30 days to 2026-11-04 there
# were 26 remux starts for 16 finished, and on 2026-11-02 the 26 GB 4K Mexico
# race started four times, each start reading the source again over NFS from
# the disks etcd shares. The Job copies the Worker's own image, node,
# tolerations and its /data and /replay-cache mounts, which is why the Worker
# reads its own pod. Only Jobs and Pods in this namespace, and no write on
# Pods: a Job's pod is created by the Job controller, not by the Worker.
resource "kubernetes_service_account_v1" "tv_worker" {
  metadata {
    name      = "tv-worker"
    namespace = local.tv_namespace
  }
  automount_service_account_token = true
}

resource "kubernetes_role_v1" "tv_worker_media_jobs" {
  metadata {
    name      = "tv-worker-media-jobs"
    namespace = local.tv_namespace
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

resource "kubernetes_role_binding_v1" "tv_worker_media_jobs" {
  metadata {
    name      = "tv-worker-media-jobs"
    namespace = local.tv_namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.tv_worker_media_jobs.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.tv_worker.metadata[0].name
    namespace = local.tv_namespace
  }
}

# Where Edges start a live quality ladder. Reads of a running session bypass
# this and go to the owning pod's IP.
resource "kubernetes_service_v1" "tv_transcoder" {
  metadata {
    name      = "tv-transcoder"
    namespace = local.tv_namespace
    labels = {
      app  = "tv"
      role = "transcoder"
    }
  }
  spec {
    selector = {
      app  = "tv"
      role = "transcoder"
    }
    port {
      port        = 80
      target_port = 8000
    }
  }
}

# Where Edges forward replay mutations and other Worker routes.
resource "kubernetes_service_v1" "tv_worker" {
  metadata {
    name      = "tv-worker"
    namespace = local.tv_namespace
    labels = {
      app  = "tv"
      role = "worker"
    }
  }
  spec {
    selector = {
      app  = "tv"
      role = "worker"
    }
    port {
      port        = 80
      target_port = 8000
    }
  }
}

# Keeps one Edge serving through voluntary disruptions such as a kured node
# drain. None for the Transcoder or the Worker: each is a single replica on
# k8s-node1, and a min_available 1 budget there would block every drain of
# node1 (stacks/claude-memory records that failure).
resource "kubernetes_pod_disruption_budget_v1" "tv_edge" {
  metadata {
    name      = "tv-edge"
    namespace = local.tv_namespace
  }
  spec {
    min_available = "1"
    selector {
      match_labels = {
        app  = "tv"
        role = "edge"
      }
    }
  }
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
  # The TypeScript Gateway since 2026-12-08 (typescript.tf, gateway_sign_in).
  service_name = local.gateway_sign_in ? kubernetes_service_v1.tv_ts["gateway"].metadata[0].name : kubernetes_service.tv.metadata[0].name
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
  # cloudflare-cache.tf has the concurrent re-measurement and the reasoning,
  # along with the Cache Rules and the accepted terms risk. Rate limiting is
  # per client behind the tunnel: tv uses its own looser limiter, keyed on
  # X-Client-Prefix (see below).
  #
  # tv is a proxied name on that `*` CNAME, so it has no record of its own.
  # f1 still resolves through the same wildcard after its cutover to a
  # redirect (f1-redirect.tf), which is what lets the Cloudflare redirect rule
  # see its requests.
  dns_type  = "proxied"
  namespace = kubernetes_namespace.tv.metadata[0].name
  name      = each.key
  # Straight to the backend since the 2026-10-16 fold: the strict Turnstile gate
  # and the shared Anubis (stacks/turnstile-gate) do the bot check.
  # The TypeScript Gateway since Python was turned off (typescript.tf,
  # python_edge): it gets every path no other route names.
  service_name     = local.python_edge ? kubernetes_service.tv.metadata[0].name : kubernetes_service_v1.tv_ts["gateway"].metadata[0].name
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
