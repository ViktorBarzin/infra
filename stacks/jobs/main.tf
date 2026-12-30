variable "image_tag" {
  type        = string
  default     = "latest" # used only when the Deployment is created; CI sets the running tag
  description = "Tag of ghcr.io/viktorbarzin/jobs used when the app or worker Deployment is (re)created. The running tag is set by the app's Woodpecker deploy (kubectl set image)."
}

variable "postgresql_host" { type = string }

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

# Jobs (Forgejo viktor/jobs, public): recruiter replies, job boards and
# pooled pay data, replacing job-hunter and recruiter-responder. Spec and
# plan in that repo: specs/001-jobs (plan.md, "Infra checklist");
# architecture in docs/architecture/jobs.md here.
#
# The module owns the namespace jobs, the web Deployment with its `migrate`
# init container, the Service, the ingress, the NetworkPolicy, the
# ExternalSecrets and the Authentik application and groups. worker.tf adds
# the pg-boss worker; telemetry.tf the Product events Write key.
#
# Both Deployments run 1 replica since go-live on 2026-12-26 (build step 15
# of the plan).
#
# Prerequisites:
# - The jobs database with connection_limit 10 (stacks/dbaas app_databases)
#   and the Vault static role pg-jobs (stacks/vault pg_app_roles, Tuesday
#   10:36).
# - Vault KV secret/jobs, seeded by hand. Generated for Jobs:
#   better_auth_secret, oidc_client_id (= jobs), app_encryption_key and
#   cdio_webhook_token. google_client_id and google_client_secret come from
#   the Google Cloud OAuth client (plan item 9). The OIDC client secret is
#   Authentik's, copied by the module to secret/generated/jobs/oidc.
#   Three keys are copies of another secret. After the source rotates, copy
#   it again with `vault kv patch secret/jobs <key>=...`:
#     claude_agent_token = secret/claude-agent-service api_bearer_token, the
#                          shared caller token of the restricted pod
#                          (stacks/claude-agent-service restricted.tf)
#     smtp_password      = the noreply@viktorbarzin.me entry of
#                          secret/platform mailserver_accounts
#     cdio_api_key       = secret/job-hunter cdio_api_key, changedetection's
#                          API key
locals {
  # Plain env for the web pod and the worker.
  app_env = [
    # Claude through claude-agent-service's restricted pod, POST
    # /v1/chat/completions with no_tools, so no new spend.
    { name = "CLAUDE_AGENT_URL", value = "http://claude-agent-restricted.claude-agent.svc.cluster.local:8080" },
    # Mail out as noreply@viktorbarzin.me through the cluster mailserver; the
    # certificate is for mail.viktorbarzin.me.
    { name = "SMTP_HOST", value = "mailserver.mailserver.svc.cluster.local" },
    { name = "SMTP_PORT", value = "587" },
    { name = "SMTP_TLS_SERVERNAME", value = "mail.viktorbarzin.me" },
    { name = "SMTP_USER", value = "noreply@viktorbarzin.me" },
    # A Mailbox on mail.viktorbarzin.me is read through the in-cluster Service.
    { name = "MAILBOX_HOST_ALIASES", value = "mail.viktorbarzin.me=mailserver.mailserver.svc.cluster.local" },
    { name = "CDIO_BASE_URL", value = "http://changedetection.changedetection.svc.cluster.local" },
    # Gmail connect stays hidden until the Google OAuth client exists
    # (plan infra checklist item 9); secret/jobs google_* hold "pending".
    { name = "GMAIL_CONNECT", value = "off" },
  ]
  extra_env = concat(local.app_env, local.telemetry_env)

  # Env var name -> property in secret/jobs, delivered by the module's
  # jobs-secrets Secret, whose keys are the env var names.
  app_secret_env = {
    APP_ENCRYPTION_KEY   = "app_encryption_key"
    GOOGLE_CLIENT_ID     = "google_client_id"
    GOOGLE_CLIENT_SECRET = "google_client_secret"
    CLAUDE_AGENT_TOKEN   = "claude_agent_token"
    SMTP_PASSWORD        = "smtp_password" # gitleaks:allow (a Vault property name, not a value)
    CDIO_WEBHOOK_TOKEN   = "cdio_webhook_token"
    CDIO_API_KEY         = "cdio_api_key"
  }
  app_secret = "jobs-secrets"
}

# The namespace's restart group, chosen once: its label and the pods' PriorityClass (ADR-0066).
locals {
  rg = local.restart_groups.nice_to_have
}

module "app" {
  source = "../../modules/kubernetes/tanstack_app"

  name          = "jobs"
  display_name  = "Jobs"
  host          = "jobs.viktorbarzin.me"
  tier          = local.tiers.aux
  restart_group = local.rg
  replicas      = 1

  # Built by GitHub Actions on the public mirror ViktorBarzin/jobs and pushed
  # to a public ghcr package, so pulls are anonymous.
  image     = "ghcr.io/viktorbarzin/jobs"
  image_tag = var.image_tag

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path

  # Open sign-up: an account that enrols through Jobs joins Jobs Users at
  # once. A homelab account in none of Jobs's groups is added by an Admin in
  # Authentik (plan research R3).
  signup_mode      = "open"
  initial_user_pks = [data.authentik_user.viktor.id]
  admin_user_pks   = [data.authentik_user.viktor.id]

  # changedetection posts watch changes to /api/webhooks/changedetection.
  ingress_from_namespaces = ["traefik", "changedetection"]

  app_secret_env = local.app_secret_env
  extra_env      = local.extra_env
  secret_env     = local.telemetry_secret_env

  ingress = {
    homepage_description = "Recruiter replies, job boards and pooled pay data"
    homepage_icon        = "mdi-briefcase-search"
    homepage_group       = "Finance & Personal"
  }
}
