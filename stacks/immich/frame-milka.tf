# Immich photo-frame for Milka (milka.barzina@gmail.com) — a third instance,
# cloned from frame-emo.tf, scoped to Milka's own Immich account and Valchedrym
# weather. Served at highlights-immich-milka.viktorbarzin.me and shown on her
# Portal Mini (Portal-0A2AB3D9FEC5) via the portal-immich-frame app. The Portal
# moved from Valchedrym to the Mladost 3 site on 2026-10-05 (LAN 192.168.3.228);
# the weather stays on Valchedrym by Viktor's choice. It was
# built with -PframeUrl=https://highlights-immich-milka.viktorbarzin.me.
#
# API key: Vault secret/emo -> immich_api_key_milka. It lives under emo's path
# rather than secret/immich because secret/immich is admin-only and emo cannot
# write there; move it alongside the other frame keys if that ever changes.
# The key is READ-ONLY by construction (asset/album/timeline read + view +
# download, no write or delete scopes) so the frame can never alter her library.
# It MUST include face.read: ImmichFrame fetches /api/faces per photo to centre
# the crop on faces, and without that scope Immich 403s and the frame answers
# 500 on every cycle while still showing the photo. Minted without it on
# 2026-08-06 and added on 2026-08-22 once the live 500s surfaced — the six
# endpoints checked at mint time did not include this one.
#
# The frame is account-wide on a date window rather than album-filtered like
# Emo's: it shows her whole library minus one exclusion album, which
# frame-milka-sync.tf keeps filled with chat clutter.
#
# Albums other people share with her are added on top, as a second account
# (frame-milka-shared-albums.tf). The Settings.yml below is a template: an init
# container replaces its "# shared-albums-account" line with that account and
# writes the result into the frame's config directory, and a nightly restart
# picks up albums shared or unshared since.

# Settings.yml holds two API keys, so ESO renders it from Vault into a Secret
# instead of a ConfigMap, and the keys stay out of the stack state.
resource "kubernetes_manifest" "frame_config_milka_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "config-milka"
      namespace = "immich"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "config-milka"
        template = {
          engineVersion = "v2"
          type          = "Opaque"
          metadata = {
            annotations = { "reloader.stakater.com/match" = "true" }
          }
          data = {
            "Settings.yml" = <<-EOF
    General:
        Layout: single
        Interval: 45
        ImageZoom: true
        ShowAlbumName: false
        ShowProgressBar: false
        ClockFormat: "HH:mm"
        PhotoDateFormat: "dd/MM/yyyy"
        # date-fns renders "eee, MMM d" as "нед, авг 23" under bg — Bulgarian
        # words in English order. Day before month is the natural order here.
        ClockDateFormat: "eee, d MMM"
        WeatherApiKey: {{ .frame_weather_api_key }}
        UnitSystem: metric
        WeatherLatLong: "43.6833,23.4667"
        # Milka reads Bulgarian. This is a locale code, not a UI translation:
        # ImmichFrame ships no string catalogue, and passes this to date-fns for
        # the clock date and to OpenWeatherMap as its `lang` (verified live:
        # lang=bg returns "ясно небе" and the town as Вълчедръм). date-fns has
        # no "en" export, so the previous value was silently falling back to
        # enUS — "bg" is a real export and does resolve.
        Language: bg
        # How long ImmichFrame holds its cached copy of the ExcludedAlbums
        # asset list, in hours. Only that list is cached — AllAssetsPool asks
        # Immich for a fresh random batch on every frame and then filters it,
        # so this interval is exactly how long a newly-excluded photo can keep
        # appearing after frame_sync_milka.py adds it. The default of 12 means
        # the daily sync would not fully take effect until mid-afternoon.
        #
        # Not 0: RefreshInterval() maps a non-positive value to a 1 ms TTL,
        # which would re-fetch the whole exclusion list on every photo.
        # Nothing else reads this cache but the AllAssetsPool asset-count
        # statistic, so one extra call an hour is the entire cost.
        #
        # RenewImagesDuration is a different setting — days, and it governs the
        # on-disk DownloadImages file cache. It does not affect exclusions.
        RefreshAlbumPeopleInterval: 1
    Accounts:
        # In-cluster Service, not the public host: the frame proxies every
        # image itself, so only this pod talks to Immich.
        - ImmichServerUrl: http://immich-server.immich.svc.cluster.local:2283
          ApiKey: {{ .frame_api_key }}
          # 1825 days covers essentially the whole library; it spans 2012-2026
          # but is overwhelmingly 2024-2026.
          ImagesFromDays: 1825
          # Skip the chat/greeting-card/screenshot album. Her library arrives
          # mostly through Viber, so a large share of it is forwarded greeting
          # cards, joke text-images, courier-app screenshots and conversation
          # captures — none of which belong on a photo frame.
          ExcludedAlbums:
            - ${local.milka_frame_excluded_albums[0]}
        # Replaced at pod start by frame_shared_albums.py with a second account
        # holding the albums shared with her; removed if there are none. Keep it
        # as the last line, at the list-item indent of Accounts.
        # shared-albums-account
    EOF
          }
        }
      }
      data = [
        { secretKey = "frame_weather_api_key", remoteRef = { key = "immich", property = "frame_weather_api_key" } },
        { secretKey = "frame_api_key", remoteRef = { key = "emo/immich_api_key_milka", property = "key" } },
      ]
    }
  }
}

resource "kubernetes_deployment" "immich-frame-milka" {
  metadata {
    name      = "immich-frame-milka"
    namespace = "immich"
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
    labels = {
      tier = local.tiers.gpu
    }
  }

  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "immich-frame-milka"
      }
    }
    strategy {
      type = "RollingUpdate"
    }
    template {
      metadata {
        labels = {
          app = "immich-frame-milka"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "immich-server.immich:2283"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          # Pinned: releases <= v1.0.33.0 crash on Immich v3 API responses, and
          # album filtering needs >= v1.0.34.0.
          image = "ghcr.io/immichframe/immichframe:v1.0.41.0"
          # IfNotPresent, deliberately NOT "Always" like frame-emo: the Kyverno
          # set-image-pull-policy ClusterPolicy rewrites pinned tags to
          # IfNotPresent at admission, so declaring "Always" makes Terraform
          # re-detect drift and restart the pod on every apply of this stack.
          # A pinned tag does not need Always to stay fresh.
          image_pull_policy = "IfNotPresent"
          name              = "immich-frame-milka"
          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            limits = {
              # 128Mi OOM-looped the kiosk renderer on frame-emo (steady ~89Mi,
              # spikes past 128Mi on image load) — same headroom here.
              memory = "256Mi"
            }
          }
          port {
            container_port = 8080
            protocol       = "TCP"
            name           = "http"
          }
          # / serves the ImmichFrame web UI with no login (it has no /health; unknown paths fall back to the same page).
          readiness_probe {
            http_get {
              path = "/"
              port = 8080
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          # From v1.0.38 ImmichFrame keeps its settings in a SQLite DB
          # (immichframe.db) in /app/Config and imports Settings.yml into it
          # only when the DB is empty. A read-only mount there
          # crash-looped v1.0.39.0 ("Cannot open the settings database in
          # '/app/Config'"). The directory is now a writable emptyDir, and the
          # render-settings init container writes Settings.yml into it. Every
          # new pod starts with an empty DB and re-imports the file, so the
          # Secret stays the source of truth (reloader restarts the pod when
          # it changes) and nothing set in the /admin UI survives a restart.
          # Having imported a config, the admin UI stays disabled because
          # IMMICHFRAME_ADMIN_PASSWORD is unset.
          volume_mount {
            name       = "data"
            mount_path = "/app/Config"
          }
        }
        # Renders /app/Config/Settings.yml from the config-milka template plus
        # the albums shared with Milka. See frame-milka-shared-albums.tf.
        init_container {
          name    = "render-settings"
          image   = "docker.io/library/python:3.15-alpine"
          command = ["python3", "/script/frame_shared_albums.py"]
          env {
            name  = "IMMICH_URL"
            value = "http://immich-server.immich.svc.cluster.local:2283"
          }
          env {
            # What the frame itself talks to; must match the first account.
            name  = "FRAME_SERVER_URL"
            value = "http://immich-server.immich.svc.cluster.local:2283"
          }
          env {
            name = "IMMICH_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.frame_key_external_secret["frame-milka-key"].manifest.metadata.name
                key  = "key"
              }
            }
          }
          env {
            name  = "EXCLUDED_ALBUMS"
            value = join(",", local.milka_frame_excluded_albums)
          }
          env {
            name  = "TEMPLATE"
            value = "/template/Settings.yml"
          }
          env {
            name  = "OUTPUT"
            value = "/app/Config/Settings.yml"
          }
          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "64Mi" }
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/Config"
          }
          volume_mount {
            name       = "config"
            mount_path = "/template"
            read_only  = true
          }
          volume_mount {
            name       = "shared-albums-script"
            mount_path = "/script"
            read_only  = true
          }
        }
        volume {
          name = "data"
          empty_dir {}
        }
        volume {
          name = "shared-albums-script"
          config_map {
            name = kubernetes_config_map.frame_milka_shared_albums_script.metadata[0].name
          }
        }
        volume {
          name = "config"
          secret {
            secret_name = kubernetes_manifest.frame_config_milka_secret.manifest.metadata.name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # set by the nightly frame-milka-refresh CronJob
    ]
  }
}

resource "kubernetes_service" "immich-frame-milka" {
  metadata {
    name      = "immich-frame-milka"
    namespace = "immich"
    labels = {
      "app" = "immich-frame-milka"
    }
  }

  spec {
    selector = {
      app = "immich-frame-milka"
    }
    port {
      port        = 80
      target_port = 8080
    }
  }
}

module "ingress_milka" {
  source = "../../modules/kubernetes/ingress_factory"
  # Photo-frame kiosk on Milka's Portal Mini, at the Mladost 3 site since
  # 2026-10-05 (before that Valchedrym). Same gating as the other two frames:
  # home-lans-only ipAllowList + dns_type "internal". The Mladost 3 router
  # does not masquerade onto the tunnel since 2026-12-16 (ADR-0050), so Traefik
  # sees the Portal's own 192.168.3.x address, which the allowlist admits. Verified 2026-10-05: the Portal
  # gets 200, an outside request to the WAN IP with this SNI gets 403.
  # NOTE: both spoke routers need rebind_domain='viktorbarzin.me' (Mladost 3
  # has it from the start). The Valchedrym router's dnsmasq had rebind_protection on, which
  # stripped the RFC1918 answer for internal-DNS hosts; fixed 2026-08-06 with
  # rebind_domain='viktorbarzin.me' on that router.
  # auth = "none": kiosk WebView, no user auth by design; gated by the home-lans-only ipAllowList instead.
  auth     = "none"
  dns_type = "internal"
  # The network-block Error page comes from the entrypoint plugin, as in frame.tf.
  extra_middlewares = ["traefik-home-lans-only@kubernetescrd"]
  namespace         = "immich"
  name              = "highlights-immich-milka"
  tls_secret_name   = var.tls_secret_name
  service_name      = "immich-frame-milka"
  extra_annotations = {
    "gethomepage.dev/description" = "Immich photo frame feed for Milka's kiosk in Mladost 3"
    "gethomepage.dev/icon"        = "immich.png"
    "gethomepage.dev/name"        = "Immich Highlights (Milka)"
  }
}
