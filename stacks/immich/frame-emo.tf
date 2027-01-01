# Immich photo-frame for Emo (emil.barzin@gmail.com) — a second instance cloned
# from the London frame in frame.tf, scoped to Emo's Immich account + Sofia
# weather. Served at highlights-immich-emo.viktorbarzin.me and shown on Emo's
# Portal Mini (Sofia) via the portal-immich-frame app.
# API key: Vault secret/immich -> frame_api_key_emo (minted on Emo's account).

# Settings.yml holds two API keys, so ESO renders it from Vault into a Secret
# instead of a ConfigMap, and the keys stay out of the stack state.
resource "kubernetes_manifest" "frame_config_emo_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "config-emo"
      namespace = "immich"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "config-emo"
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
        WeatherApiKey: {{ .frame_weather_api_key }}
        UnitSystem: metric
        WeatherLatLong: "42.6977,23.3219"
        Language: en
    Accounts:
        # In-cluster Service, not the public host: the frame proxies every
        # image itself, so only this pod talks to Immich.
        - ImmichServerUrl: http://immich-server.immich.svc.cluster.local:2283
          ApiKey: {{ .frame_api_key }}
          ImagesFromDays: 365
          ExcludedAlbums:
            - b703c7e1-943f-44c4-9ebb-ae3ee41473dd
    EOF
          }
        }
      }
      data = [
        { secretKey = "frame_weather_api_key", remoteRef = { key = "immich", property = "frame_weather_api_key" } },
        { secretKey = "frame_api_key", remoteRef = { key = "immich", property = "frame_api_key_emo" } },
      ]
    }
  }
}

resource "kubernetes_deployment" "immich-frame-emo" {
  metadata {
    name      = "immich-frame-emo"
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
        app = "immich-frame-emo"
      }
    }
    strategy {
      type = "RollingUpdate"
    }
    template {
      metadata {
        labels = {
          app = "immich-frame-emo"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "immich-server.immich:2283"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          # immich_v3: upstream compat tag for Immich v3 — see frame.tf for the
          # full story; repin to a versioned tag once upstream releases v3 support.
          image = "ghcr.io/immichframe/immichframe:v1.0.41.0"
          # Always-pull: nodes had a STALE cached immich_v3 (pre-v1.0.34,
          # before Immich-v3 album loading was fixed) and IfNotPresent kept
          # reusing it, breaking ExcludedAlbums. Force a fresh pull.
          name = "immich-frame-emo"
          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            limits = {
              # 128Mi OOM-looped the kiosk renderer (steady ~89Mi, spikes past
              # 128Mi on image load) — raised to 256Mi 2026-07-06.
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
          # '/app/Config'"). The directory is now a writable emptyDir with
          # Settings.yml mounted into it. Every new pod starts with an empty DB
          # and re-imports the file, so the Secret stays the source of
          # truth (reloader restarts the pod when it changes) and nothing set
          # in the /admin UI survives a restart. Having imported a config, the
          # admin UI stays disabled because IMMICHFRAME_ADMIN_PASSWORD is unset.
          volume_mount {
            name       = "data"
            mount_path = "/app/Config"
          }
          volume_mount {
            name       = "config"
            mount_path = "/app/Config/Settings.yml"
            sub_path   = "Settings.yml"
            read_only  = true
          }
        }
        volume {
          name = "data"
          empty_dir {}
        }
        volume {
          name = "config"
          secret {
            secret_name = kubernetes_manifest.frame_config_emo_secret.manifest.metadata.name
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

resource "kubernetes_service" "immich-frame-emo" {
  metadata {
    name      = "immich-frame-emo"
    namespace = "immich"
    labels = {
      "app" = "immich-frame-emo"
    }
  }

  spec {
    selector = {
      app = "immich-frame-emo"
    }
    port {
      port        = 80
      target_port = 8080
    }
  }
}

module "ingress_emo" {
  source = "../../modules/kubernetes/ingress_factory"
  # Photo-frame kiosk display on Emo's Portal Mini (Sofia LAN) — WebView
  # pulling images via an Immich API key; no user login possible on the
  # device. Same LAN-only gating as frame.tf: home-lans-only ipAllowList +
  # dns_type "internal" (Emo's Portal already resolves this host internally
  # via Technitium; the public internal-IP record covers any resolver).
  # LAN-only design: docs/plans/2026-07-04-immich-frame-lan-only-design.md.
  # auth = "none": kiosk WebView, no user auth by design; gated by the home-lans-only ipAllowList instead.
  auth     = "none"
  dns_type = "internal"
  # The network-block Error page comes from the entrypoint plugin, as in frame.tf.
  extra_middlewares = ["traefik-home-lans-only@kubernetescrd"]
  namespace         = "immich"
  name              = "highlights-immich-emo"
  tls_secret_name   = var.tls_secret_name
  service_name      = "immich-frame-emo"
  extra_annotations = {
    "gethomepage.dev/description" = "Immich photo frame feed for Emo's kiosk"
    "gethomepage.dev/icon"        = "immich.png"
    "gethomepage.dev/name"        = "Immich Highlights (Emo)"
  }
}
