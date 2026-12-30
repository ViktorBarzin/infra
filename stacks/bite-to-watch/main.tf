variable "image_tag" {
  type        = string
  default     = "latest"
  description = "Image tag used when the Deployment is (re)created. The running tag is set by the Woodpecker deploy (kubectl set image)."
}

variable "postgresql_host" { type = string }
variable "nfs_server" { type = string }

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

# bite-to-watch: Meal mode for a Child watching YouTube on an old iPad
# (Forgejo viktor/bite-to-watch, spec specs/001-meal-mode). An Orion
# extension on the iPad streams the front camera as H.264 over one WebSocket
# (/api/device/stream); this app decodes it with ffmpeg, tracks the face with
# onnxruntime on CPU and pauses YouTube when the Child stops eating. Viktor and
# emo use the Control page (/control) from their phones.
#
# secret/bite-to-watch holds better_auth_secret and oidc_client_id, seeded by
# hand on 2026-12-13, and mqtt_username and mqtt_password, added 2026-12-17.
#
# One replica only: the meal state, the open device socket and the decoder
# run in the process (plan.md, Complexity Tracking).
locals {
  namespace = "bite-to-watch"
}

# Camera video, kept 90 days and deleted by the app's nightly sweep. Never
# backed up: scripts/nfs-mirror.sh excludes /bite-to-watch-video/ (Viktor's
# call, 2026-12-12). About 45 MB per meal.
module "video" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "bite-to-watch-video"
  namespace          = local.namespace
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/bite-to-watch-video"
  storage            = "50Gi"
  storage_class_name = "nfs-pve"
  depends_on         = [module.app]
}

# Face landmark files, kept forever and backed up like every other service
# directory.
module "data" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "bite-to-watch-data"
  namespace          = local.namespace
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/bite-to-watch"
  storage            = "10Gi"
  storage_class_name = "nfs-pve"
  depends_on         = [module.app]
}

# The namespace's restart group, chosen once: its label and the pods' PriorityClass (ADR-0066).
locals {
  rg = local.restart_groups.nice_to_have
}

module "app" {
  source = "../../modules/kubernetes/tanstack_app"

  name          = "bite-to-watch"
  display_name  = "Bite to watch"
  tier          = local.tiers.aux
  restart_group = local.rg

  # Private repo, private ghcr package: Kyverno clones ghcr-credentials into
  # this namespace (stacks/kyverno ghcr_private_namespaces).
  image              = "ghcr.io/viktorbarzin/bite-to-watch"
  image_tag          = var.image_tag
  image_pull_secrets = ["ghcr-credentials"]

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path

  extra_env = [
    { name = "VIDEO_DIR", value = "/video" },
    { name = "LANDMARKS_DIR", value = "/data/landmarks" },
    # ha-sofia's Mosquitto broker: the app publishes Home Assistant MQTT
    # discovery for the Хранене dashboard (bite-to-watch ADR 0001).
    { name = "MQTT_URL", value = "mqtt://192.168.1.8:1883" },
    # The live Camera view (go2rtc.tf, bite-to-watch ADR 0002): the app
    # forwards the iPad's WHIP offer to the API and reads and publishes RTSP.
    { name = "GO2RTC_API_URL", value = "http://go2rtc.bite-to-watch.svc.cluster.local:1984" },
    { name = "GO2RTC_RTSP_URL", value = "rtsp://go2rtc.bite-to-watch.svc.cluster.local:8554/camera" },
  ]

  # A non-admin ha-sofia user, bite-to-watch, made on 2026-12-17; the
  # Mosquitto add-on accepts Home Assistant logins.
  app_secret_env = {
    MQTT_USERNAME = "mqtt_username"
    MQTT_PASSWORD = "mqtt_password" # gitleaks:allow (a Vault property name, not a value)
    # go2rtc's RTSP login (user bite-to-watch); go2rtc.tf reads the same key.
    GO2RTC_RTSP_PASSWORD = "go2rtc_rtsp_password" # gitleaks:allow (a Vault property name, not a value)
  }

  volumes = [
    { name = "video", claim_name = "bite-to-watch-video", mount_path = "/video" },
    { name = "data", claim_name = "bite-to-watch-data", mount_path = "/data" },
  ]

  # ffmpeg decodes the camera stream and onnxruntime measures about 8 frames
  # a second, about 40 ms of CPU each (measured on the devvm Xeon).
  resources = {
    requests = { cpu = "500m", memory = "512Mi" }
    limits   = { memory = "1536Mi" }
  }

  # Viktor and emo are the Adults; nobody else needs access.
  initial_user_pks = [data.authentik_user.viktor.id, data.authentik_user.emo.id]
  admin_user_pks   = [data.authentik_user.viktor.id]

  ingress = {
    homepage_description = "Meal mode: YouTube waits for the next bite"
    homepage_icon        = "mdi-silverware-fork-knife"
    homepage_group       = "Family"
  }
}
