############################################################################
# ha-london-jobs: periodic work for the London Home Assistant Pi, run here
# instead of on the Pi (docs/architecture/london-site.md, "Home Assistant Pi").
#
# The Pi 3 has 953 MB of RAM and freezes under memory pressure until the
# hardware watchdog resets it. The jobs below ran there as command_line
# sensors, each starting a Python process in the Core container: the radio's
# now playing every minute (1,440 a day), the recorder watchdog every 2
# minutes (720 a day, about 17 MB and 0.9 s each) and the sleep stage cleanup
# hourly. None needs the Pi: two read and write ha-london's history database,
# in Sofia's Postgres since 2026-11-28, and the radio one reads the stations'
# streams. They run here as a Loop (ADR-0069, docs/agents/loops.md) since
# 2027-01-01, and talk to Home Assistant over its API.
#
#   radio-now-playing    every min    scripts/ha-london/radio_nowplaying.py
#   recorder-watchdog    every 5 min  scripts/ha-london/recorder_watchdog.py
#   sleep-stage-cleanup  hourly       scripts/ha-london/sleep_stage_cleanup.py
#
# The database jobs connect as the static role ha_london (stacks/dbaas,
# ha_london_db.tf); libpq takes the password from PGPASSWORD, so no URL
# carries it. Home Assistant calls use the London long-lived token.
############################################################################

resource "kubernetes_manifest" "ha_london_jobs_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ha-london-jobs"
      namespace = "health"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ha-london-jobs"
        template = {
          data = {
            PGPASSWORD = "{{ .pg_password }}"
            # ha-london long-lived token from its canonical home (secret/openclaw
            # -> skill_secrets JSON, key home_assistant_token = London).
            HA_TOKEN = "{{ .skill_secrets | fromJson | dig \"home_assistant_token\" \"\" }}"
          }
        }
      }
      data = [
        {
          secretKey = "pg_password"
          remoteRef = { key = "viktor", property = "pg_ha_london_password" }
        },
        {
          secretKey = "skill_secrets"
          remoteRef = { key = "openclaw", property = "skill_secrets" }
        },
      ]
    }
  }
  depends_on = [kubernetes_namespace.health]
}

# Mounted without subPath, so each run reads the current scripts.
resource "kubernetes_config_map" "ha_london_jobs_scripts" {
  metadata {
    name      = "ha-london-jobs-scripts"
    namespace = kubernetes_namespace.health.metadata[0].name
  }
  data = {
    "radio_nowplaying.py"    = file("${path.module}/../../scripts/ha-london/radio_nowplaying.py")
    "recorder_watchdog.py"   = file("${path.module}/../../scripts/ha-london/recorder_watchdog.py")
    "sleep_stage_cleanup.py" = file("${path.module}/../../scripts/ha-london/sleep_stage_cleanup.py")
  }
}

# The cleanup's undo files (the original rows of each run that writes, kept
# 30 days by the script). A few KB each.
resource "kubernetes_persistent_volume_claim" "ha_london_jobs_undo" {
  wait_until_bound = false
  metadata {
    name      = "ha-london-jobs-undo"
    namespace = kubernetes_namespace.health.metadata[0].name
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
}

module "ha_london_jobs_loop" {
  source = "../../modules/kubernetes/loop"
  tasks = {
    radio-now-playing = {
      schedule = "* * * * *"
      command  = "python3 -u /scripts/radio_nowplaying.py"
    }
    recorder-watchdog = {
      schedule = "*/5 * * * *"
      command  = "python3 -u /scripts/recorder_watchdog.py"
    }
    sleep-stage-cleanup = {
      schedule = "7 * * * *"
      command  = "python3 -u /scripts/sleep_stage_cleanup.py --db-env HA_LONDON_DB_URL --prefix sensor.viktor_barzins_iphone_17 --undo-dir /undo"
    }
  }
}

resource "kubernetes_deployment" "ha_london_jobs" {
  metadata {
    name      = "ha-london-jobs"
    namespace = kubernetes_namespace.health.metadata[0].name
    labels = {
      app  = "ha-london-jobs"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      # One pod at a time: the undo volume is ReadWriteOnce, and two
      # watchdogs could both restart Core.
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "ha-london-jobs"
      }
    }
    template {
      metadata {
        labels = {
          app = "ha-london-jobs"
        }
      }
      spec {
        priority_class_name = local.rg.class
        init_container {
          name  = module.ha_london_jobs_loop.init.name
          image = module.ha_london_jobs_loop.init.image
          args  = module.ha_london_jobs_loop.init.args
          volume_mount {
            name       = module.ha_london_jobs_loop.volume
            mount_path = module.ha_london_jobs_loop.mount_path
          }
        }
        container {
          name = module.ha_london_jobs_loop.container_name
          # python3, psycopg2 and websockets come baked into job-runtime (images/job-runtime).
          image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:6e5da68a8f8165228f6f4e520caaeb65c9292bd9b70c976fc9585f071be9883f"
          command = module.ha_london_jobs_loop.command
          port {
            name           = module.ha_london_jobs_loop.port.name
            container_port = module.ha_london_jobs_loop.port.number
          }
          env_from {
            secret_ref {
              name = "ha-london-jobs"
            }
          }
          env {
            name  = "HA_LONDON_DB_URL"
            value = "postgresql://ha_london@${var.postgresql_host}:5432/ha_london?application_name=ha-london-jobs"
          }
          env {
            name  = "HA_URL"
            value = "https://ha-london.viktorbarzin.me"
          }
          volume_mount {
            name       = module.ha_london_jobs_loop.volume
            mount_path = module.ha_london_jobs_loop.mount_path
            read_only  = true
          }
          volume_mount {
            name       = "scripts"
            mount_path = "/scripts"
            read_only  = true
          }
          volume_mount {
            name       = "undo"
            mount_path = "/undo"
          }
          # Each Python run peaks near 40 MB and up to three overlap at :05 and
          # :07; plus 16Mi for supercronic.
          resources {
            requests = {
              cpu    = "20m"
              memory = "96Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
        volume {
          name = module.ha_london_jobs_loop.volume
          empty_dir {}
        }
        volume {
          name = "scripts"
          config_map {
            name = kubernetes_config_map.ha_london_jobs_scripts.metadata[0].name
          }
        }
        volume {
          name = "undo"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.ha_london_jobs_undo.metadata[0].name
          }
        }
      }
    }
  }
  depends_on = [kubernetes_manifest.ha_london_jobs_external_secret]
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],         # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
    ]
  }
}
