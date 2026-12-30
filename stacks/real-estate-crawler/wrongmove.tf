# The new Wrongmove app: the TypeScript rebuild in web/ of
# immovika/realestate-crawler (docs/adr/0005-typescript-rebuild-on-the-app-stack.md,
# docs/plans/2026-11-29-market-launch.md step 6), on the shared first-party app
# module (modules/kubernetes/tanstack_app/README.md). The module owns the
# namespace wrongmove, the ExternalSecrets, the Deployment with its `migrate`
# init container, the Service, the ingress, the NetworkPolicy and the Authentik
# application, groups and tokens.
#
# This file merges at cutover, on the same branch as authentik.tf. Until then
# the Python app in main.tf serves wrongmove.viktorbarzin.me. Both ingresses
# name that host, and the old /api ingress has the longer Traefik rule, so
# with both present the old API answers the new app's /api calls. The cutover
# commit therefore removes module.ingress and module.ingress-api in the same
# apply (realestate-crawler docs/runbooks/cutover.md).
#
# Prerequisites, all in place on 2026-12-01:
# - Vault KV secret/wrongmove: better_auth_secret, oidc_client_id
#   (= wrongmove), oidc_client_secret, mapbox_token and slack_webhook_url,
#   seeded by hand on 2026-11-29; smtp_user, smtp_password, vapid_public_key
#   and vapid_private_key, added on 2026-12-01 (realestate-crawler bead
#   wm-alerts-secrets).
# - The mailbox wrongmove@viktorbarzin.me, which sends alert email: its
#   password in Vault secret/platform mailserver_accounts and its self-alias
#   in mailserver_aliases, so the @viktorbarzin.me catch-all leaves its mail
#   alone (stacks/mailserver).
# - The `wrongmove` database with PostGIS (stacks/dbaas app_databases) and the
#   Vault static role pg-wrongmove (stacks/vault pg_app_roles).
# - "wrongmove" in ghcr_private_namespaces (stacks/kyverno), which copies the
#   ghcr-credentials Secret into the namespace: ghcr.io/immovika/wrongmove is
#   a private package.

variable "postgresql_host" { type = string }

locals {
  # Alerts (realestate-crawler web/src/server/env.server.ts smtpSettings and
  # webPushSettings), for the app pods and the worker, which sends them. Mail
  # goes to the homelab mailserver's Service and on through Brevo. Its
  # certificate names mail.viktorbarzin.me, so SMTP_TLS_SERVERNAME checks it
  # by that name. The mailserver lets wrongmove@ send only as itself, which is
  # the From the app uses by default.
  wrongmove_alert_env = [
    { name = "SMTP_HOST", value = "mailserver.mailserver.svc.cluster.local" },
    { name = "SMTP_PORT", value = "587" },
    { name = "SMTP_TLS_SERVERNAME", value = "mail.viktorbarzin.me" },
    { name = "VAPID_SUBJECT", value = "mailto:wrongmove@viktorbarzin.me" },
  ]
  # Env var -> property in Vault secret/wrongmove, the same name in lower case.
  wrongmove_alert_secret_env = {
    for name in ["SMTP_USER", "SMTP_PASSWORD", "VAPID_PUBLIC_KEY", "VAPID_PRIVATE_KEY"] : name => lower(name)
  }
  # The module's <name>-secrets Secret, which app_secret_env fills. Its keys
  # are the env var names.
  wrongmove_app_secret = "wrongmove-secrets"
  # AI jobs (realestate-crawler web/src/server/env.server.ts
  # claudeAgentSettings, bead wm-31j0), for the app pods and the worker.
  # The owner decided on 2026-12-06 that they go through claude-agent-service's
  # restricted pod (stacks/claude-agent-service/restricted.tf), not an
  # Anthropic API key. Its CLAUDE_AGENT_TOKEN is a copy of Vault
  # secret/claude-agent-service api_bearer_token, the shared caller token,
  # in secret/wrongmove as claude_agent_token. AI_MONTHLY_BUDGET_USD is the
  # owner's approved cap of $25 a month (web/src/server/ai/budget.server.ts).
  wrongmove_ai_env = [
    { name = "CLAUDE_AGENT_URL", value = "http://claude-agent-restricted.claude-agent.svc.cluster.local:8080" },
    { name = "AI_MONTHLY_BUDGET_USD", value = "25" },
  ]
  wrongmove_ai_secret_env = { CLAUDE_AGENT_TOKEN = "claude_agent_token" }
}

variable "wrongmove_image_tag" {
  type        = string
  default     = "55fb35ef"
  description = "Tag of ghcr.io/immovika/wrongmove used when the Deployment is (re)created. The running tag is set by the app's deploy (kubectl set image). build-web.yml keeps 5 versions, so set this to the tag the cutover deploys."
}

# The namespace's restart group, chosen once: its label and the pods' PriorityClass (ADR-0066).
locals {
  rg = local.restart_groups.nice_to_have
}

module "wrongmove" {
  source = "../../modules/kubernetes/tanstack_app"

  name          = "wrongmove"
  display_name  = "Wrongmove"
  tier          = local.tiers.aux
  restart_group = local.rg
  # The namespace carries its own ResourceQuota (wrongmove-embed.tf): the
  # tier-4-aux one holds 3Gi of requests, too few beside wrongmove-embed.
  namespace_labels = { "resource-governance/custom-quota" = "true" }

  image              = "ghcr.io/immovika/wrongmove"
  image_tag          = var.wrongmove_image_tag
  image_pull_secrets = ["ghcr-credentials"]

  # Pods are rolled one at a time. Each stopping pod keeps serving for 10 s
  # so Traefik drops it first, and a node drain leaves one running. The app
  # keeps no state that only one process may hold: rate-limit windows are per
  # pod, the points cache is per process, and realtime is Postgres NOTIFY.
  # Three web pods since 2026-12-19, for the launch load test at twice the
  # load (spec 003-launch-caching in realestate-crawler).
  replicas               = 3
  strategy               = "RollingUpdate"
  pre_stop_sleep_seconds = 10
  min_available          = 1

  # The module's default limit of 256Mi is too small. A local build on the
  # prod copy (2026-12-01) peaked at 176 MiB over 6 searches one at a time,
  # the broad rent search (10,867 points, 10,000 summaries) among them, and
  # then used 109 MiB. 6 broad rent searches at once peaked at 329 MiB and
  # 10 at 434 MiB.
  resources = {
    requests = { cpu = "50m", memory = "256Mi" }
    limits   = { memory = "768Mi" }
  }

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path
  # Wrongmove keeps its own GlitchTip wiring (telemetry.tf, decided 2026-12-03).
  error_reports = false

  # SLACK_WEBHOOK_URL tells the owner about each new hunter
  # (web/src/server/hunter-arrivals.server.ts). It is a copy of secret/viktor
  # alertmanager_slack_api_url. mapbox_token is read at build time only
  # (VITE_MAPBOX_TOKEN in build-web.yml), so the pod does not get it.
  #
  # epc_api_token is not in secret/wrongmove yet (bead wm-owner-api-keys). An
  # ExternalSecret that names a missing property fails as a whole, so it is
  # added here in the apply after it is seeded. Until then the EPC job skips.
  #
  # The alert settings (local.wrongmove_alert_secret_env) and the AI token
  # (local.wrongmove_ai_secret_env) come from it too.
  app_secret_env = merge(
    { SLACK_WEBHOOK_URL = "slack_webhook_url" },
    local.wrongmove_alert_secret_env,
    local.wrongmove_ai_secret_env,
  )

  extra_env = concat([
    # Travel times (web/src/server/routing): the osm-routing stack's Services.
    { name = "OSRM_FOOT_URL", value = "http://osrm-foot.osm-routing.svc.cluster.local:5000" },
    { name = "OSRM_BICYCLE_URL", value = "http://osrm-bicycle.osm-routing.svc.cluster.local:5000" },
    { name = "OTP_URL", value = "http://otp.osm-routing.svc.cluster.local:8080" },
    # The shared webhook posts to its own default channel unless a message
    # names one. The Python app posts to #alerts, so the new one does too.
    { name = "SLACK_CHANNEL", value = "#alerts" },
    # Lets an admin start a sweep from the app (POST /api/refresh). It stayed
    # off until the cutover so nobody scraped Rightmove beside the Python app.
    { name = "LISTING_REFRESH", value = "on" },
    # Guests search and open properties with no account (realestate-crawler
    # specs/001-guest-access). Saving anything still needs an account.
    { name = "PUBLIC_MODE", value = "on" },
    # Each access request is approved at the sign-in that files it, so a new
    # account, or an existing Authentik account outside the Wrongmove groups,
    # is a member at once (@viktorbarzin/auth 1.3.0 approval "auto").
    # signup_mode stays "request": the access-request policy is what admits
    # an existing account, and it exists only in request mode.
    { name = "ACCESS_APPROVAL", value = "auto" },
  ], local.wrongmove_alert_env, local.wrongmove_ai_env)
  # TELEMETRY_WRITE_KEY, SENTRY_DSN, SENTRY_BROWSER_DSN (telemetry.tf).
  secret_env = local.wrongmove_telemetry_secret_env

  # The groups from authentik.tf. "Wrongmove Users" already exists and is
  # imported there, so today's members keep access.
  users_group  = "Wrongmove Users"
  admins_group = "Wrongmove Admins"
  agents_group = "Wrongmove Agents"
  # Sign-up files an access request, which the app approves at once
  # (ACCESS_APPROVAL above); an admin can still approve on /admin/requests
  # a request that automatic approval could not. initial_user_pks applies
  # only when the group is created, so it changes nothing on the imported one.
  signup_mode      = "request"
  initial_user_pks = [local.wrongmove_owner_pk]
  admin_user_pks   = [local.wrongmove_owner_pk]
  # An existing Authentik account in none of the groups above reaches /pending
  # and files an access request, instead of Authentik's access-denied page
  # (bead wm-uzmb). Must equal ACCESS_REQUEST_STATE_PREFIX in
  # web/src/server/access-request-state.server.ts, which every Wrongmove
  # sign-in puts on its OAuth state.
  existing_account_state_prefix = "request."
  # email_verified true only for vouched accounts, so a legacy account goes
  # only to the person who owns its email (web/src/server/legacy/claim.server.ts).
  email_scope_mapping_id = local.wrongmove_email_scope_mapping_id

  ingress = {
    homepage_description = "Property search"
    homepage_icon        = "home-assistant.png"
    homepage_group       = "Finance & Personal"
    # A cold page load sends 92 to 116 requests to this host, all within 2 s
    # and at most 112 in one second (measured 2026-12-01 on a local build at
    # 1440x900 and 390x844, on /, /list, /split and a property page): about
    # 100 build files, since the service worker fetches the 69 it stores on
    # the first visit, plus the icons and 4 to 10 API calls (44 in all with
    # the service worker blocked). The default burst of 50
    # would refuse half of it. 300 holds two cold loads and a fast list
    # scroll; the app's own per-route limits still cap search and detail.
    rate_limit = { average = 100, burst = 300 }
    # Search and property detail answer anyone since guest access
    # (realestate-crawler specs/001-guest-access), so a plain HTTP client could
    # copy every listing. The strict gate checks every request, the API too;
    # a browser solves Turnstile once per 30 days per network, and trusted
    # networks skip it. Non-GET requests still pass (the shared Anubis allows
    # them), so one-click unsubscribe from mail providers keeps working.
    # Daily caps in the app hold a crawler that drives a real browser
    # (realestate-crawler specs/002-extraction-limits, edge.*).
    turnstile        = true
    turnstile_strict = true
    anti_ai_scraping = true
  }
}
