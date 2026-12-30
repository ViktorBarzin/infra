# Deletes unconfirmed email sign-ups once their email link has expired
# (signup-passkey.tf, "The app path").
#
# An email sign-up writes an INACTIVE account marked
# attributes.signup_email = "unconfirmed" before the person opens the email
# link. Left in place, it would hold that address: the Google, GitHub and
# Facebook sources match accounts by email, active or not (google-source.tf),
# so a later Google sign-up with that address would land on the dead account.
#
# An account is deleted only when all of these hold, the same test the email
# prompt uses (local.signup_email_stale):
#   - it is inactive and carries signup_email = "unconfirmed", which only the
#     email prompt writes and the login stage removes, so social, invited and
#     confirmed accounts never match, even when an admin deactivates one;
#   - it was created more than 1 hour ago;
#   - no unexpired email link (FlowToken) exists for it. The link lasts 1 hour
#     from when it is sent, after the passkey step.
#
# `ak shell` on the server image, with the server's own configuration Secret,
# rather than an API token: deleting users through the API would need a
# token allowed to delete any user. The log names only pks and counts.

resource "kubernetes_cron_job_v1" "signup_passkey_sweep" {
  metadata {
    name      = "signup-passkey-sweep"
    namespace = "authentik"
  }
  spec {
    # Hourly since 2026-12-05: one deletion in 573 quarter-hour runs.
    schedule                      = "17 * * * *"
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        active_deadline_seconds    = 600
        ttl_seconds_after_finished = 3600
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            container {
              name  = "sweep"
              image = "ghcr.io/goauthentik/server:${module.authentik.version}"
              args = ["shell", "-c", <<-EOT
                ${local.signup_email_stale}

                from authentik.core.models import User

                swept = []
                for user in User.objects.filter(is_active=False, attributes__signup_email="unconfirmed"):
                    if signup_email_stale(user):
                        swept.append(user.pk)
                        user.delete()
                print("signup-passkey-sweep: deleted", len(swept), "unconfirmed accounts", swept)
              EOT
              ]
              env_from {
                secret_ref {
                  name = "goauthentik"
                }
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
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config] # KYVERNO_LIFECYCLE_V1
  }
}
