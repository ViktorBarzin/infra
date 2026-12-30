############################################################################
# whoop-cycle-to-ha — Anca's menstrual cycle phase on ha-london.
#
# Anca logs her period in WHOOP (Menstrual Cycle Insights). WHOOP's public
# developer API carries no menstrual data, and WHOOP does not write it to
# Health Connect, so this reads the private endpoint the WHOOP app uses:
#   GET api.prod.whoop.com/womens-health-service/v1/menstrual-cycle-insights
# with a token from WHOOP's Cognito proxy (email + password login). The
# endpoint and login flow come from github.com/briangaoo/whoop-mcp. It is
# unofficial and against WHOOP's terms, so it can break whenever WHOOP changes
# its app, and carries a (low, accepted) risk to Anca's paid account.
#
# It runs ONCE A DAY, so a period Anca logs in the app reaches ha-london within
# a day. Each run is one token refresh and one read. A password login makes
# WHOOP email Anca a code, so the job keeps WHOOP's ~30-day refresh token in the
# Secret whoop-cycle-to-ha-session and logs in with a code only when that token
# is missing or expired: about once a month. It writes the cycle anchor into persisted HA helpers
# (input_datetime.anca_cycle_start, input_number.anca_cycle_length /
# anca_period_length, input_datetime.anca_cycle_last_sync); the ha-london
# automation "Anca cycle phase (local advance)" computes input_text.anca_cycle_phase
# and input_number.anca_cycle_day LOCALLY at 00:05 from those helpers, so the
# phase stays current on a day the read fails. Past the usual cycle length it
# keeps counting and stays Luteal: Anca logs each period in WHOOP, and only the
# next sync after that moves the cycle start. The script jitters its start time
# (JITTER_SECONDS) so the request does not land on a clock boundary, and sends
# the WHOOP app's own identity headers.
#
# Since 2026-11-12 WHOOP answers a PASSWORD login from the home IPv4 address
# (the one the pods use) with 401 "Authentication Failed", and
# accepts the same password over IPv6. The refresh token works from the pod.
# So when the saved token expires, the job tries ONE password login, trashes
# the code email WHOOP still sends, and fails with PasswordLoginRejected;
# CronJobFailingRepeatedly then alerts. Seed a new token by running the
# password + code login once from the devvm, which reaches WHOOP over IPv6, and
# patch the token into whoop-cycle-to-ha-session.
#
# Recovery, HRV and sleep reach ha-london separately, through the official
# API and the HACS integration prankstr/hassio-whoop.
# Logic and tests: files/whoop_cycle_to_ha.py, files/test_whoop_cycle_to_ha.py.
############################################################################

resource "kubernetes_manifest" "whoop_cycle_to_ha_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "whoop-cycle-to-ha"
      namespace = "health"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "whoop-cycle-to-ha"
        template = {
          data = {
            WHOOP_EMAIL           = "{{ .email }}"
            WHOOP_PASSWORD        = "{{ .password }}"
            WHOOP_INSTALLATION_ID = "{{ .installation_id }}"
            # Gmail app password to read + delete the WHOOP login-code email.
            GMAIL_USER         = "{{ .email }}"
            GMAIL_APP_PASSWORD = "{{ .gmail_app_password }}"
            # ha-london long-lived token from its canonical home (secret/openclaw
            # -> skill_secrets JSON, key home_assistant_token = London).
            HA_TOKEN = "{{ .skill_secrets | fromJson | dig \"home_assistant_token\" \"\" }}"
          }
        }
      }
      data = [
        {
          secretKey = "email"
          remoteRef = { key = "whoop-anca", property = "email" }
        },
        {
          secretKey = "password"
          remoteRef = { key = "whoop-anca", property = "password" }
        },
        {
          secretKey = "installation_id"
          remoteRef = { key = "whoop-anca", property = "installation_id" }
        },
        {
          secretKey = "gmail_app_password"
          remoteRef = { key = "whoop-anca", property = "gmail_app_password" }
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

# WHOOP's refresh token for Anca's account. The CronJob owns the value;
# Terraform creates the Secret empty and then leaves it alone.
resource "kubernetes_secret_v1" "whoop_cycle_to_ha_session" {
  metadata {
    name      = "whoop-cycle-to-ha-session"
    namespace = kubernetes_namespace.health.metadata[0].name
  }
  data = {
    refresh_token = ""
  }
  lifecycle {
    ignore_changes = [data]
  }
}

resource "kubernetes_service_account_v1" "whoop_cycle_to_ha" {
  metadata {
    name      = "whoop-cycle-to-ha"
    namespace = kubernetes_namespace.health.metadata[0].name
  }
}

# The job may read and update only its own session Secret.
resource "kubernetes_role_v1" "whoop_cycle_to_ha_session" {
  metadata {
    name      = "whoop-cycle-to-ha-session"
    namespace = kubernetes_namespace.health.metadata[0].name
  }
  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    resource_names = [kubernetes_secret_v1.whoop_cycle_to_ha_session.metadata[0].name]
    verbs          = ["get", "patch"]
  }
}

resource "kubernetes_role_binding_v1" "whoop_cycle_to_ha_session" {
  metadata {
    name      = "whoop-cycle-to-ha-session"
    namespace = kubernetes_namespace.health.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.whoop_cycle_to_ha_session.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.whoop_cycle_to_ha.metadata[0].name
    namespace = kubernetes_namespace.health.metadata[0].name
  }
}

# The script is shipped verbatim from files/; any change there re-applies this stack.
resource "kubernetes_config_map" "whoop_cycle_to_ha_script" {
  metadata {
    name      = "whoop-cycle-to-ha-script"
    namespace = kubernetes_namespace.health.metadata[0].name
  }
  data = {
    "whoop_cycle_to_ha.py" = file("${path.module}/files/whoop_cycle_to_ha.py")
  }
}

resource "kubernetes_cron_job_v1" "whoop_cycle_to_ha" {
  metadata {
    name      = "whoop-cycle-to-ha"
    namespace = kubernetes_namespace.health.metadata[0].name
  }

  spec {
    # 09:37 UTC daily; the script then sleeps a random 0-60 min
    # (JITTER_SECONDS) so the WHOOP request does not land on a predictable
    # boundary.
    schedule                      = "37 9 * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 300

    job_template {
      metadata {}
      spec {
        # Must exceed the jitter window (3600s) plus the work.
        active_deadline_seconds = 4200
        # No retry: a failed run usually means a failed WHOOP login, and a
        # retry adds a second one plus another code email to Anca. The
        # next daily run is the retry.
        backoff_limit              = 0
        ttl_seconds_after_finished = 3600
        template {
          metadata {
            labels = {
              app = "whoop-cycle-to-ha"
            }
          }
          spec {
            priority_class_name  = local.rg.class
            restart_policy       = "Never"
            service_account_name = kubernetes_service_account_v1.whoop_cycle_to_ha.metadata[0].name

            container {
              name = "whoop-cycle-to-ha"
              # python3 and requests come baked into job-runtime (images/job-runtime).
              image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
              command = ["python3", "/scripts/whoop_cycle_to_ha.py"]
              env_from {
                secret_ref {
                  name = "whoop-cycle-to-ha"
                }
              }
              env {
                name  = "HA_URL"
                value = "https://ha-london.viktorbarzin.me"
              }
              env {
                name  = "SESSION_SECRET"
                value = kubernetes_secret_v1.whoop_cycle_to_ha_session.metadata[0].name
              }
              env {
                name  = "JITTER_SECONDS"
                value = "3600"
              }
              volume_mount {
                name       = "script"
                mount_path = "/scripts"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "128Mi"
                }
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.whoop_cycle_to_ha_script.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  depends_on = [
    kubernetes_manifest.whoop_cycle_to_ha_external_secret,
    kubernetes_role_binding_v1.whoop_cycle_to_ha_session,
  ]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}
