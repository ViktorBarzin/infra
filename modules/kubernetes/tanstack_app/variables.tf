# Inputs for one first-party TanStack Start app (ADR-0001 in app-stack
# docs/adr/0001-default-app-stack.md). Defaults follow the ADR; README.md explains each
# choice and the env contract the app reads.

# --- Identity of the app -------------------------------------------------------

variable "name" {
  type        = string
  description = "App slug, a DNS label. Also the namespace, Deployment, Service, container, OAuth client_id, Authentik application slug, Vault KV name and the default database name."

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.name))
    error_message = "name is a DNS label: a lowercase letter, then lowercase letters, digits and dashes."
  }
}

variable "display_name" {
  type        = string
  description = "Human name, e.g. \"Tasks\". The Authentik application name and the prefix of the default group names."
}

variable "namespace" {
  type        = string
  default     = null
  description = "Kubernetes namespace. null means var.name."
}

variable "namespace_labels" {
  type        = map(string)
  default     = {}
  description = "Extra labels on the namespace, for example chrome-service.viktorbarzin.me/client = \"true\" for a caller of chrome-service's CDP port. The module's own tier, istio-injection and restart_group labels win over these."
}

variable "tier" {
  type        = string
  default     = "4-aux"
  description = "Tier label on the namespace and Deployment (local.tiers in the stack)."
}

variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
  description = "The namespace's restart group: pass one entry of local.restart_groups from the stack root, e.g. local.restart_groups.nice_to_have. It sets the namespace's restart-group label (the wave it comes back in after a Proxmox host restart) and annotations, and the pods' PriorityClass (ADR-0066, docs/agents/new-app.md)."
}

# --- Image and pod ----------------------------------------------------------------

variable "image" {
  type        = string
  description = "Image repository without a tag, e.g. \"ghcr.io/viktorbarzin/tasks\"."
}

variable "image_tag" {
  type        = string
  description = "Tag used when the Deployment is (re)created. The running tag is set by the app's Woodpecker deploy (kubectl set image), and both image fields are ignore_changes'd (CI_SETS_IMAGE)."
}

variable "replicas" {
  type        = number
  default     = 1
  description = "Pod count. Each pod holds a pool of 4 plus 1 LISTEN connection on the shared Postgres (ADR-0001 budget), so more replicas spend more of it."
}

variable "strategy" {
  type        = string
  default     = "Recreate"
  description = "Deployment strategy. Recreate keeps one realtime LISTEN connection and one writer during a rollout. RollingUpdate surges one pod and removes none until it is Ready (maxSurge 1, maxUnavailable 0); the app must then hold no state that only one process may have."
  validation {
    condition     = contains(["Recreate", "RollingUpdate"], var.strategy)
    error_message = "strategy is Recreate or RollingUpdate."
  }
}

variable "pre_stop_sleep_seconds" {
  type        = number
  default     = 0
  description = "Seconds a stopping pod keeps serving before it gets SIGTERM, so Traefik drops it from the Service first. 0 adds no preStop hook. Runs `bun -e` in the app container (distroless images have no sleep binary). Keep it under 25: the pod has 30 s in all, and the app drains for up to 5 s after SIGTERM."
  validation {
    condition     = var.pre_stop_sleep_seconds >= 0 && var.pre_stop_sleep_seconds <= 25
    error_message = "pre_stop_sleep_seconds is 0 to 25."
  }
}

variable "min_available" {
  type        = number
  default     = null
  description = "When set, a PodDisruptionBudget keeps at least this many pods during a node drain. Set it below replicas, or a drain can never evict a pod."
  validation {
    condition     = var.min_available == null || (var.min_available >= 1 && var.min_available < var.replicas)
    error_message = "min_available is at least 1 and below replicas."
  }
}

variable "http_port" {
  type        = number
  default     = 3000
  description = "Port the app serves HTTP on. The image defaults PORT to 3000; any other value is passed as PORT."
}

variable "metrics_port" {
  type        = number
  default     = 9090
  description = "Port that serves /metrics. The image defaults METRICS_PORT to 9090; any other value is passed as METRICS_PORT. The ingress never routes it; the Service's prometheus.io annotations point at it."
}

variable "image_pull_secrets" {
  type        = list(string)
  default     = []
  description = "Pull secrets for a private image, e.g. [\"ghcr-credentials\"] (a ghcr package pushed from a private GitHub repo is private). The namespace must also be on the Kyverno ghcr_private_namespaces allowlist, which copies that Secret in."
}

variable "service_account" {
  type = object({
    name            = string
    automount_token = optional(bool, false)
  })
  default     = null
  description = "A service account of the module's own for the pod. null means the namespace's default service account and the provider's pod defaults, as before. automount_token = true mounts an API token, for an app that reads the Kubernetes API with RBAC the stack binds to this account."
}

variable "resources" {
  type = object({
    requests = map(string)
    limits   = map(string)
  })
  default = {
    requests = { cpu = "50m", memory = "128Mi" }
    limits   = { memory = "256Mi" }
  }
  description = "App container resources. tasks measured about 50 MiB idle."
}

variable "migrate_resources" {
  type = object({
    requests = map(string)
    limits   = map(string)
  })
  default = {
    requests = { cpu = "50m", memory = "64Mi" }
    limits   = { memory = "256Mi" }
  }
  description = "Resources of the `migrate` init container."
}

variable "app_secret_env" {
  type        = map(string)
  default     = {}
  description = "Env var name -> property in secret/<vault_kv_name>, delivered through the `<name>-secrets` ExternalSecret. Empty means no such ExternalSecret."
}

variable "extra_env" {
  type = list(object({
    name  = string
    value = string
  }))
  default     = []
  description = "Plain env vars appended after the platform env. A list because env order is part of the pod spec."
}

variable "secret_env" {
  type = list(object({
    name     = string
    secret   = string
    key      = string
    optional = optional(bool, true)
  }))
  default     = []
  description = "Env vars read one key at a time from a Kubernetes Secret the stack owns (secret_key_ref), appended after extra_env. For values that do not live in secret/<vault_kv_name>, e.g. the telemetry Write key and DSN (docs/runbooks/product-analytics.md). optional defaults to true, so the pod starts before the Secret exists. Reloader restarts the pod when one of these Secrets changes."
}

variable "volumes" {
  type = list(object({
    name       = string
    claim_name = string
    mount_path = string
    read_only  = optional(bool, false)
  }))
  default     = []
  description = "PVCs mounted into the app container (not the migrate init container), e.g. an nfs_volume claim. Any volume sets fs_group_change_policy = OnRootMismatch, so the kubelet does not re-own every file on the volume at each pod start."
}

variable "config_map_volumes" {
  type = list(object({
    name       = string
    config_map = string
    mount_path = string
    optional   = optional(bool, false)
  }))
  default     = []
  description = "ConfigMaps the stack owns, mounted read-only as directories into the app container (not the migrate init container), so the kubelet refreshes the files when the ConfigMap changes. E.g. Cloud's Homelab Service list (stacks/cloud homelab_services.tf). optional = true starts the pod before the ConfigMap exists, for a ConfigMap in the module's own namespace that the stack can only create after the module. fs_group_change_policy is unchanged: a ConfigMap volume is small."
}

variable "error_reports" {
  type        = bool
  default     = true
  description = "Give the app its GlitchTip projects and DSNs with no manual step (errors.tf): projects <name> (browser) and <name>-server in org viktor, and SENTRY_BROWSER_DSN and SENTRY_DSN from the `<name>-errors` ExternalSecret. False for an app that wires its own SENTRY_* env."

  validation {
    condition = !var.error_reports || length(setintersection(
      toset(["SENTRY_DSN", "SENTRY_BROWSER_DSN"]),
      toset(concat([for e in var.extra_env : e.name], [for e in var.secret_env : e.name], keys(var.app_secret_env))),
    )) == 0
    error_message = "error_reports sets SENTRY_DSN and SENTRY_BROWSER_DSN itself. Remove them from extra_env, secret_env and app_secret_env, or set error_reports = false."
  }
}

variable "kube_config_path" {
  type        = string
  description = "Kubeconfig for the one-time kubectl exec into GlitchTip (errors.tf). Every stack has var.kube_config_path from terragrunt.hcl; pass that."
}

variable "emit_group_env" {
  type        = bool
  default     = true
  description = "Emit AUTH_USERS_GROUP, AUTH_ADMINS_GROUP (and AUTH_AGENTS_GROUP when set) after the platform env. False only for an app that reads its group names from code."
}

# --- Hostnames -----------------------------------------------------------------

variable "root_domain" {
  type        = string
  default     = "viktorbarzin.me"
  description = "Domain the default host sits under."
}

variable "host" {
  type        = string
  default     = null
  description = "Full hostname. null means \"<name>.<root_domain>\". Passed to ingress_factory as full_host only when set."
}

variable "extra_hosts" {
  type        = list(string)
  default     = []
  description = "More hostnames for the same app, each with its own ingress and the same middlewares, and no DNS record in our zone. For a domain whose DNS lives elsewhere, such as a tunnel in its owner's Cloudflare account. List the https:// origins in extra_public_origins as well."
}

variable "extra_public_origins" {
  type        = list(string)
  default     = []
  description = "Extra https:// origins, appended after https://<host> to PUBLIC_ORIGINS and to the OAuth provider's redirect URIs."
}

variable "tls_secret_name" {
  type        = string
  sensitive   = true
  description = "Wildcard TLS secret name (Kyverno clones it into the namespace)."
}

variable "ingress" {
  type = object({
    dns_type                       = optional(string, "proxied")
    custom_content_security_policy = optional(string, "frame-ancestors 'none'")
    extra_middlewares              = optional(list(string), ["traefik-strip-auth-headers@kubernetescrd"])
    anti_ai_scraping               = optional(bool, false)
    turnstile                      = optional(bool, false)
    turnstile_strict               = optional(bool, false)
    homepage_description           = optional(string)
    homepage_icon                  = optional(string)
    homepage_group                 = optional(string)
    rate_limit = optional(object({
      average = number
      burst   = number
    }))
  })
  default     = {}
  description = <<-EOT
    ingress_factory settings. The ingress is always auth = "app" with the
    default rate limit, whose real-ip plugin sets the X-Real-Ip that Better
    Auth's rate limiter keys on. Defaults:
      custom_content_security_policy  frame-ancestors 'none'. The default
                                      csp-headers middleware lets any
                                      *.<root_domain> page frame the app.
      extra_middlewares               strip-auth-headers, so no public route
                                      carries a client-sent X-authentik-*.
      anti_ai_scraping = false        every page past the sign-in wall needs
                                      a session, so there is nothing to mine,
                                      and the bot-block forwardAuth would sit
                                      on every API call.
      turnstile = false               installed PWAs run in a standalone
                                      webview and a Turnstile pass is tied to
                                      the network that solved it, so a phone
                                      changing networks would meet the
                                      challenge page mid-session.
      turnstile_strict = false        with turnstile on, check every request,
                                      not only HTML pages, so a script cannot
                                      skip the check by asking for JSON. Set it
                                      for an app whose API answers anyone.
      rate_limit = null               the default 10/50 per-client limiter.
                                      Set { average, burst } for an app whose
                                      cold load is over 50 requests: the
                                      module then makes its own per-client
                                      limiter and puts real-ip in front of it.
  EOT
}

variable "ingress_from_namespaces" {
  type        = list(string)
  default     = ["traefik"]
  description = "Namespaces allowed to reach http_port."
}

variable "metrics_from_namespaces" {
  type        = list(string)
  default     = ["monitoring"]
  description = "Namespaces allowed to reach metrics_port."
}

# --- Database ------------------------------------------------------------------

variable "postgresql_host" {
  type        = string
  description = "Shared CNPG host (var.postgresql_host in the stack)."
}

variable "database" {
  type = object({
    name       = optional(string)
    user       = optional(string)
    vault_role = optional(string)
  })
  default     = {}
  description = "Database name, role and Vault static role. Defaults: replace(name, \"-\", \"_\") for both name and user, \"pg-<name>\" for the role. The database comes from the dbaas app_databases map and the role from the vault pg_app_roles map."
}

variable "vault_kv_name" {
  type        = string
  default     = null
  description = "Vault KV v2 secret under mount `secret` holding better_auth_secret, oidc_client_id and any app_secret_env properties. null means var.name. The OIDC client secret is not read from here: Authentik generates it (secret/generated/<name>/oidc)."
}

# --- Authentik -------------------------------------------------------------------

variable "authentik_url" {
  type        = string
  default     = "https://authentik.viktorbarzin.me"
  description = "Authentik base URL. AUTHENTIK_API_URL and the issuer and discovery URLs derive from it."
}

variable "signup_mode" {
  type        = string
  default     = "request"
  description = "\"request\": new accounts wait for an admin to approve them in the app. \"open\": sign-up adds them to the users group at once. Open mode is passed to the app as SIGNUP_MODE=open."

  validation {
    condition     = contains(["request", "open"], var.signup_mode)
    error_message = "signup_mode is \"request\" or \"open\"."
  }
}

variable "existing_account_state_prefix" {
  type        = string
  default     = null
  description = "Request mode only: the OAuth state prefix the app puts on a sign-in that may ask for access. Set, it creates the \"<name>-access-request\" policy (modules/authentik/app_signup) and binds it to the application, so an existing account in none of the app's groups reaches pending_path instead of Authentik's access-denied page. null binds nothing."
}

variable "pending_path" {
  type        = string
  default     = "/pending"
  description = "Path in the app a requester lands on after signing up in request mode."
}

variable "users_group" {
  type        = string
  default     = null
  description = "Member group. null means \"<display_name> Users\"."
}

variable "admins_group" {
  type        = string
  default     = null
  description = "Admin group (approves requests in the app). null means \"<display_name> Admins\"."
}

variable "agents_group" {
  type        = string
  default     = null
  description = "Optional group for non-human clients. null means none is created or bound."
}

variable "initial_user_pks" {
  type        = list(number)
  default     = []
  description = "Authentik user pks seeded into the users group on creation only; later approvals are runtime state. Admins are not members by default, so list the app's owner here too."
}

variable "admin_user_pks" {
  type        = list(number)
  default     = []
  description = "Authentik user pks in the admins group. Authoritative: members added in the Authentik UI are removed on the next apply. In request mode at least one is required, since only an admin can approve access requests."
}

variable "bind_home_server_admins" {
  type        = bool
  default     = true
  description = "Also let Home Server Admins sign in, as for every other app here."
}

variable "oidc_callback_path" {
  type        = string
  default     = "/api/auth/callback/authentik"
  description = "Better Auth 1.7 callback for providerId \"authentik\" (<basePath>/callback/<providerId>)."
}

variable "email_scope_mapping_id" {
  type        = string
  default     = null
  description = "ID of an OAuth2 scope mapping for scope `email` that the provider sends in place of Authentik's managed scope-email. null means the managed one, which always sends email_verified false. stacks/cloud passes one that sends email_verified true for vouched accounts."
}

variable "access_token_validity" {
  type        = string
  default     = "minutes=15"
  description = "ADR-0001: access tokens last 15 minutes at most, so removing someone from the group takes effect within that time."
}

variable "grant_types" {
  type        = list(string)
  default     = ["authorization_code"]
  description = "OAuth grant types. Set explicitly: Authentik 2026.x creates a provider with an empty list, which refuses every authorize request. The module adds refresh_token to this list (Cloud spec 002-app-sign-in, infra item 7)."
}

variable "invalidation_flow" {
  type        = string
  default     = "b0a43377-0fa6-45d1-89fc-ed298bb1bb53"
  description = "default-provider-invalidation-flow, pinned as in stacks/tripit and stacks/f1-stream."
}

variable "reader_managed_by" {
  type        = string
  default     = "infra/modules/kubernetes/tanstack_app"
  description = "managed_by attribute on the membership-reader service account. tasks passes its old path so the attribute stays unchanged."
}
