# What the console and the reconciler Deployments get (milestones M4 and M5):
# the console's cluster role, the env both processes read and the
# reconciler's credential files. Locals only (plus var.postgresql_host,
# var.builds_enabled and var.image_prune, which have no other inputs), so
# tests/cloud-deploy.test.sh checks them offline against the cloud repo's
# src/server/env.server.ts. console.tf and reconciler.tf turn them into
# resources; docs/architecture/cloud.md has the credentials table.

# The M5 switch for builds and Deploys (buildsConfig() in the cloud code).
# On since 2026-11-14. Since 2026-11-17 the GitHub tokens are narrow ones
# from secret/cloud/github-narrow (cloud B08b; docs/runbooks/cloud.md,
# "Turning builds on"). Off is the M5 rollback: the reconciler stops polling branches
# and dispatching builds, and everything else keeps working.
variable "builds_enabled" {
  type    = bool
  default = true
}

# Pruning old App images from ghcr (cloud backlog B36,
# src/reconciler/packages.ts): each App keeps its newest 10 images and every
# one a Deploy or job still uses. "dry-run" logs each version it would
# delete and deletes none; "off" is the rollback. docs/runbooks/cloud.md,
# "Old App images". The first release runs dry-run; "on" follows once the
# dry-run lines in the reconciler log read right.
variable "image_prune" {
  type    = string
  default = "dry-run"
  validation {
    condition     = contains(["on", "dry-run", "off"], var.image_prune)
    error_message = "image_prune is on, dry-run or off."
  }
}

# Cloud backlog B13: Renovate on App repos. The Forgejo login the
# renovate-cloud-apps CronJob runs as (stacks/renovate): "cloud-renovate",
# never renovate-bot. Set, the console names it on GET /api/v1/instance, and
# `cloud new` and `cloud renovate enable` add it, the topic cloud-app and
# Cloud's status account (cloud-bot) to App repos. Empty keeps Renovate off on Cloud. Set it only after Vault
# secret/cloud/system holds forgejo_status_token (runbook, "Renovate on App
# repos"): without that token Cloud runs no check builds and posts no
# status, so Renovate's pull requests would wait forever.
variable "renovate_account" {
  type = string
  # On since 2026-11-17: secret/cloud/system holds forgejo_status_token.
  default = "cloud-renovate"
}

# Builder v2 (cloud backlog B05): the builder's age recipient. Cloud seals
# each build's job to it; its identity is the GitHub secret CLOUD_JOB_KEY of
# ViktorBarzin/cloud-builder, and a copy is in Vault secret/cloud/builder
# (job_key), which the reconciler cannot read. A public key, so it is
# committed here. Empty refuses every build (dispatch_failed) once the
# cloud release with B05 runs. docs/runbooks/cloud.md, "Builder v2 keys".
variable "builder_job_recipient" {
  type    = string
  default = "age1qepje2u80n6mpvcmx9dw3ysk2srlppgqakse0vk6awpwa63ufanqjdkqdp"
  validation {
    condition     = var.builder_job_recipient == "" || can(regex("^age1[02-9ac-hj-np-z]{58}$", var.builder_job_recipient))
    error_message = "builder_job_recipient is an age X25519 recipient (age1...) or empty."
  }
}

locals {
  # One name each, defined in access_rules.tf: the console module's name is
  # the namespace the admission policies name, and the reconciler's objects
  # carry its service account's name.
  cloud_console_name = local.cloud_namespace
  cloud_console_sa   = "cloud-console"
  cloud_reconciler   = local.cloud_reconciler_sa

  # The console's DATABASE_URL, which the reconciler shares. Written out here
  # so tests/cloud-deploy.test.sh can evaluate it offline; a precondition on
  # the reconciler Deployment checks it against module.console.database_url.
  cloud_database_url = "postgres://${local.cloud_console_name}@${var.postgresql_host}:5432/${local.cloud_console_name}"

  # The second Authentik client, for the CLI and MCP sign-in (cli_sign_in.tf).
  cloud_cli_client_id = "cloud-cli"
  cloud_authentik_url = "https://authentik.viktorbarzin.me"

  # The registry hosts a Project File may name for a published image (the
  # cloud repo's spec 003-app-sources, image.registry-allowed;
  # IMAGE_REGISTRIES). Cloud's Plan refuses any other host. Each must be an
  # explicit host of Kyverno's require-trusted-registries
  # (stacks/kyverno/modules/kyverno/image-conditions.tf,
  # trusted_registry_patterns), or the Plan would accept an image the
  # cluster refuses at admission; tests/cloud-deploy.test.sh checks it. The
  # homelab's own registries are left out: Cloud refuses them as reserved
  # (IMAGE_RESERVED_PREFIXES), and admission too (access_rules.tf,
  # cloud_image_owner). One list for the console, which plans, and the
  # reconciler, which shares the instance config.
  cloud_image_registries = [
    "docker.io", "ghcr.io", "quay.io", "lscr.io", "registry.k8s.io", "gcr.io",
    "mcr.microsoft.com", "codeberg.org", "registry.gitlab.com", "nvcr.io",
  ]

  # TakenHosts in the console (src/server/taken-hosts.server.ts in the cloud
  # repo) lists namespaces with Cloud's label, and every Ingress and
  # IngressRoute, cluster-wide, so a Plan refuses a host the homelab already
  # routes. Read only, and nothing else: no Secrets, no ConfigMaps, no write.
  # The reconciler reads the same objects itself before each apply
  # (local.cloud_reconciler_cluster_rules in access_rules.tf).
  cloud_console_cluster_rules = [
    { api_groups = [""], resources = ["namespaces"], verbs = ["get", "list"], resource_names = null },
    { api_groups = ["networking.k8s.io"], resources = ["ingresses"], verbs = ["get", "list"], resource_names = null },
    { api_groups = ["traefik.io"], resources = ["ingressroutes"], verbs = ["get", "list"], resource_names = null },
  ]

  # Appended to the tanstack_app module's platform env (DATABASE_URL,
  # OIDC_DISCOVERY_URL, the group names and the rest).
  cloud_console_env = concat([
    # Plans ask the cluster for taken hosts; needs the token and the role above.
    { name = "TAKEN_HOSTS_FROM_CLUSTER", value = "true" },
    # Bearer tokens from both Authentik clients: the console's own (device
    # code on the confidential client) and cloud-cli (public, refreshable).
    { name = "API_TOKEN_AUDIENCES", value = join(",", [local.cloud_console_name, local.cloud_cli_client_id]) },
    # The agent client: the API verifies cloud-cli tokens against it, and
    # `cloud login` and the MCP Protected Resource Metadata use it
    # (docs/architecture/cloud.md, "Agent sign-in").
    { name = "AGENT_OIDC_CLIENT_ID", value = local.cloud_cli_client_id },
    { name = "AGENT_OIDC_DISCOVERY_URL", value = "${local.cloud_authentik_url}/application/o/${local.cloud_cli_client_id}/.well-known/openid-configuration" },
    # M5: the Metrics tab and the logs tab. In-cluster, no auth; the console
    # reaches both through the tier 4-aux egress allow (docs/architecture/
    # cloud.md, "Network").
    { name = "PROMETHEUS_URL", value = local.cloud_prometheus_url },
    { name = "LOKI_URL", value = local.cloud_loki_url },
    # The same switch as the reconciler's: GET /api/v1/builds answers from
    # it, and the Deploys tab and the Add Service wizard say pushes do not
    # deploy while it is false. Unset, the console counts builds as on.
    { name = "BUILDS_ENABLED", value = tostring(var.builds_enabled) },
    # B38: the one address Apps reach the internet from, which the console's
    # Connect panel, /help/apps and `cloud help apps` print. Project pods
    # leave through the home WAN, SNATed to config.tfvars public_ip (the same
    # value the non-proxied A records use), so a new WAN address reaches
    # Cloud with the next apply of this stack. A DNS name would not do: the
    # cluster's resolvers answer *.viktorbarzin.me with internal addresses.
    # Pod IPv6 is ULA with no NAT66, so Apps reach the internet over IPv4 only.
    { name = "CLOUD_OUTBOUND_IPV4", value = var.public_ip },
    # Buckets (cloud B26). `cloud bucket ls`, `cp` and `rm` go through the
    # console, which calls Garage's S3 with the Project's own Bucket key,
    # never the admin token. It reads that key from Vault
    # (secret/cloud/<namespace>/_cloud/bucket-<service>) as Kubernetes auth
    # role cloud-console-buckets (stacks/vault cloud.tf), logging in with its
    # service account token, and takes the S3 address from that entry.
    # Namespace cloud has no egress policy, and Garage's NetworkPolicy
    # (stacks/garage) admits namespace cloud on 3900.
    { name = "VAULT_ADDR", value = local.cloud_secretstore_vault_server },
    { name = "VAULT_KUBERNETES_MOUNT", value = local.cloud_secretstore_project_mount },
    { name = "VAULT_CONSOLE_ROLE", value = local.cloud_console_vault_role },
    # Grants (cloud spec 001-grants): the Homelab Service list Plans check
    # requests against (local.cloud_homelab_services_file).
    { name = "HOMELAB_SERVICES_FILE", value = local.cloud_homelab_services_file },
    # Spec 003-app-sources: the hosts a published image may come from
    # (local.cloud_image_registries above).
    { name = "IMAGE_REGISTRIES", value = join(",", local.cloud_image_registries) },
    ], var.renovate_account == "" ? [] : [
    { name = "RENOVATE_ACCOUNT", value = var.renovate_account },
  ])

  # The console's Vault role for Bucket keys (stacks/vault cloud.tf, policy
  # cloud-console-buckets: read on secret/cloud/+/_cloud/bucket-* only).
  cloud_console_vault_role = "cloud-console-buckets"

  cloud_prometheus_url = "http://prometheus-server.monitoring.svc.cluster.local"
  cloud_loki_url       = "http://loki.monitoring.svc.cluster.local:3100"
  # Forgejo's Service in namespace forgejo (port 80), and its Authentik login
  # source: `forgejo admin auth list` shows 1 "Authentik" (checked
  # 2026-11-13; the source is disabled for new sign-ins, and the accounts it
  # made still carry it).
  cloud_forgejo_url            = "http://forgejo.forgejo.svc.cluster.local"
  cloud_forgejo_auth_source_id = 1

  # secret/cloud/system keys copied into the console's Secret, by env name.
  # buildApiSettings() reads both inline:
  #   SECRETS_PUBLIC_KEY  the X25519 public key (SPKI PEM) the API seals App
  #                       secrets with; the reconciler holds the private key
  #   GITHUB_API_TOKEN    optional, a GitHub token with no permissions, so
  #                       the private-repo check is not rate limited to 60
  #                       requests an hour
  # Never secrets_private_key: the console only seals.
  cloud_console_system_keys = {
    SECRETS_PUBLIC_KEY = "secrets_public_key"
    GITHUB_API_TOKEN   = "github_api_token"
  }
  cloud_console_system_secret = "${local.cloud_console_name}-console-system"

  # The secret/cloud/system overrides the reconciler gets as files
  # (systemSecretsFromEnv() in the cloud code). Without them it reads the same
  # keys from Vault with its own token (src/reconciler/system-secrets.ts,
  # every 5 minutes), so the files are a copy that keeps working while Vault
  # does not answer. An empty file counts as unset and falls back to Vault.
  cloud_reconciler_system_keys = {
    GITHUB_DISPATCH_TOKEN   = "github_dispatch_token"
    GITHUB_OWNER_READ_TOKEN = "github_owner_read_token"
    FORGEJO_READ_TOKEN      = "forgejo_read_token"
    FORGEJO_ADMIN_TOKEN     = "forgejo_admin_token"
    SECRETS_PRIVATE_KEY     = "secrets_private_key"
    # Optional. The reconciler skips Vault once the files set every other
    # key, so the delete token must come as a file too, or gone Apps' ghcr
    # images are never deleted (found 2026-11-14, rows stuck at 0 attempts).
    GHCR_DELETE_TOKEN = "ghcr_delete_token"
    # Builder v2 (B05): Cloud's age identity, which opens the build logs the
    # builder sealed to its recipient. Never the console's, never GitHub's.
    BUILD_LOG_KEY = "build_log_key"
    # Notifications (cloud B04): the password of Cloud's own mail account
    # (SMTP_USERNAME below). An empty file turns email off; the reconciler
    # logs it and keeps email deliveries pending.
    SMTP_PASSWORD = "smtp_password"
    # Check builds (cloud B13): cloud-bot's write:repository token that posts
    # the commit status cloud/build. Optional like the delete token, and for
    # the same reason a file: with every other key a file, the reconciler
    # never asks Vault, so without this it posts nothing and makes no check
    # builds (found 2026-11-17 after the token went into Vault).
    FORGEJO_STATUS_TOKEN = "forgejo_status_token"
    # Error reports (plan 2026-12-05-zero-setup-error-reports): GlitchTip
    # user cloud-reconciler's token for org cloud (stacks/glitchtip
    # cloud_org.tf). Optional and a file for the same reason as the two above.
    GLITCHTIP_TOKEN = "glitchtip_token"
    # Tailnet Grants (cloud spec 001-grants, BD22): the Headscale API key
    # that mints and deletes a pre-authorized node key per Grant. An
    # Operator writes it into secret/cloud/system by hand; stacks/authentik
    # cloud-apps.tf also writes that path and carries the key over unchanged
    # (cloud_system_carried_keys). Optional and a file for the same reason
    # as the three above: with the other keys files, the reconciler never
    # reads Vault, so headscale_api_key would never be read.
    # Accepted risk (Viktor, 2026-12-23; the cloud repo's
    # docs/build/grants-infra.md): a Headscale API key is a full admin
    # credential, and acl.hujson's tagOwners do not limit which tags it
    # mints, so a reconciler bug could mint a key for tag:fleet and its ACL
    # rights. Cloud refuses to mint any tag a tailnet entry of the Homelab
    # Service list does not name; Headscale has no narrower key.
    HEADSCALE_API_KEY = "headscale_api_key"
  }
  cloud_reconciler_system_secret = "${local.cloud_reconciler}-system"

  # The ExternalSecrets read all of secret/cloud/system (dataFrom extract) and
  # write only these keys. ESO renders templates with missingkey=error, so
  # `{{ .github_dispatch_token }}` would fail the whole sync until Viktor
  # stores that token; `index` renders a missing key as "" instead. The
  # Secret key is the Vault key with dashes.
  cloud_reconciler_system_template = {
    for env, key in local.cloud_reconciler_system_keys : replace(key, "_", "-") => "{{ index . \"${key}\" }}"
  }
  cloud_console_system_template = {
    for env, key in local.cloud_console_system_keys : replace(key, "_", "-") => "{{ index . \"${key}\" }}"
  }

  # Env from Secret keys (the module's secret_env). Optional, so the pod
  # starts before the Secret exists; an empty value counts as unset.
  cloud_console_secret_env = [
    for env, key in local.cloud_console_system_keys : {
      name     = env
      secret   = local.cloud_console_system_secret
      key      = replace(key, "_", "-")
      optional = true
    }
  ]

  # The reconciler's credentials, each a file in a mounted Secret, read again
  # on every job (src/reconciler/credentials.ts), so a rotation reaches the
  # next job without a restart; Reloader restarts the pod as well, after the
  # running job (local.cloud_reconciler_reload). <NAME>_FILE points at
  # <mount>/<key>.
  #   CLOUD_STATE_URL  the cloud_state database URL with the cloud_state
  #                    password (Vault static role pg-cloud-state), for the
  #                    OpenTofu pg backend and the state-schema drop
  #   POSTGRES_PROVISIONER_PASSWORD  cloud_provisioner (pg-cloud-provisioner)
  #   REGISTRY_TOKEN   the read:packages ghcr token from secret/cloud/system
  #                    (ghcr_pull_token), copied into each Project; M5 also
  #                    reads the digest a build pushed with it
  #   GITHUB_DISPATCH_TOKEN, GITHUB_OWNER_READ_TOKEN, FORGEJO_READ_TOKEN,
  #   FORGEJO_ADMIN_TOKEN, SECRETS_PRIVATE_KEY  M5, from secret/cloud/system
  #                    (local.cloud_reconciler_system_keys). These are read
  #                    once at start, so Reloader's restart is what brings a
  #                    rotated value in.
  #   GARAGE_ADMIN_TOKEN  B26, Garage's admin token from secret/cloud/garage
  #                    (ExternalSecret cloud-reconciler-garage), optional.
  #   AUTHENTIK_TOKEN  cloud spec 002-app-sign-in, the reconciler's
  #                    Authentik key from secret/cloud/reconciler-authentik
  #                    (ExternalSecret cloud-reconciler-authentik), optional.
  # Cloud's own database password is the console's cloud-db-creds, read by
  # @viktorbarzin/pg on every new connection like the console does, so it
  # needs no restart (reload = false).
  cloud_reconciler_files = merge(
    {
      DATABASE_PASSWORD             = { secret = "${local.cloud_console_name}-db-creds", secret_key = "DB_PASSWORD", key = "password", mount = "/secrets/db", reload = false }
      CLOUD_STATE_URL               = { secret = "${local.cloud_reconciler}-postgres", secret_key = "state-url", key = "state-url", mount = "/secrets/postgres", reload = true }
      POSTGRES_PROVISIONER_PASSWORD = { secret = "${local.cloud_reconciler}-postgres", secret_key = "provisioner-password", key = "provisioner-password", mount = "/secrets/postgres", reload = true }
      REGISTRY_TOKEN                = { secret = "${local.cloud_reconciler}-registry", secret_key = "token", key = "token", mount = "/secrets/registry", reload = true }
      # Buckets (cloud B26): Garage's admin token, from its own Vault path
      # secret/cloud/garage (stacks/garage writes it), never
      # secret/cloud/system. Optional: until stacks/garage has written it
      # the file is missing and the pod still starts, and Cloud reports
      # Buckets as unavailable.
      GARAGE_ADMIN_TOKEN = { secret = "${local.cloud_reconciler}-garage", secret_key = "admin-token", key = "admin-token", mount = "/secrets/garage", reload = true, optional = true }
      # Domain Grants (cloud spec 001-grants, I12, BD22): the Cloudflare token
      # that edits DNS records in the custom zones only, from its own Vault
      # path secret/cloud/cloudflare-dns (key token), which stacks/cloudflared
      # writes. Optional like the Garage token: until that path exists the
      # pod starts without the file and Cloud makes no domain record.
      CLOUDFLARE_DNS_TOKEN = { secret = "${local.cloud_reconciler}-cloudflare-dns", secret_key = "token", key = "token", mount = "/secrets/cloudflare-dns", reload = true, optional = true }
      # App sign-in (cloud spec 002-app-sign-in, D33, BD15): the reconciler's
      # own Authentik key, with which it makes and deletes each App's
      # application, public client, groups, bindings and agents. Its own
      # Vault path secret/cloud/reconciler-authentik (field token), which
      # stacks/authentik writes (cloud-reconciler.tf,
      # module.cloud_reconciler_token), never secret/cloud/system: the
      # reconciler image before spec 002 reads all of cloud/system as a data
      # source into every Project's state. Optional like the Garage token:
      # until that path exists the pod starts without the file, Apps whose
      # sign-in objects exist render from app_sign_ins, and a job that must
      # make one is retried. Accepted risk (Viktor, D33): the key holds
      # global rights, equivalent to an Authentik administrator's
      # (cloud-reconciler.tf says what a leaked key can do); only the
      # reconciler reads it.
      AUTHENTIK_TOKEN = { secret = "${local.cloud_reconciler}-authentik", secret_key = "token", key = "token", mount = "/secrets/authentik", reload = true, optional = true }
    },
    {
      for env, key in local.cloud_reconciler_system_keys : env => {
        secret = local.cloud_reconciler_system_secret, secret_key = replace(key, "_", "-"), key = replace(key, "_", "-"), mount = "/secrets/system", reload = true
      }
    },
  )

  # The Homelab Service list (cloud spec 001-grants, I1): ConfigMap
  # cloud-homelab-services (homelab_services.tf), mounted as a directory into
  # the console and the reconciler, so the kubelet refreshes the file when
  # the list changes. Cloud reads it again after 30 s.
  # A name, not a reference: the ConfigMap lives in module.console's
  # namespace, and the module mounts it.
  cloud_homelab_services_config_map = "cloud-homelab-services"
  cloud_homelab_services_mount      = "/etc/cloud/homelab-services"
  cloud_homelab_services_file       = "${local.cloud_homelab_services_mount}/homelab-services.json"

  cloud_reconciler_reload = sort(distinct([for f in local.cloud_reconciler_files : f.secret if f.reload]))

  # Settings besides the files. Everything else stays at the defaults in the
  # cloud repo's src/app.config.ts (`reconciler`), which name this cluster.
  cloud_reconciler_env = concat(
    [
      { name = "DATABASE_URL", value = local.cloud_database_url },
      # The address the SecretStores it renders must carry; admission refuses
      # any other (M2 spike: a VAULT_ADDR from the shell was refused).
      { name = "VAULT_ADDR", value = local.cloud_secretstore_vault_server },
      { name = "POSTGRES_HOST", value = var.postgresql_host },
      # Each job's temporary directory, on the emptyDir; the root
      # filesystem is read-only.
      { name = "RECONCILER_WORK_DIR", value = "/tmp" },
      { name = "HOME", value = "/tmp" },
      # M5 (buildsConfig()). The builder repo, the GitHub owner and the
      # minutes allowance stay at the code's defaults.
      { name = "BUILDS_ENABLED", value = tostring(var.builds_enabled) },
      { name = "FORGEJO_URL", value = local.cloud_forgejo_url },
      { name = "FORGEJO_AUTH_SOURCE_ID", value = tostring(local.cloud_forgejo_auth_source_id) },
      # B05: the builder's job recipient (variable above).
      { name = "BUILD_JOB_RECIPIENT", value = var.builder_job_recipient },
      # The images every Project's edge and oauth2-proxy run, from the same
      # locals the admission policies pin (access_rules.tf), so a Renovate
      # bump here moves the rendered image and the policy together. A second
      # pin in the cloud repo drifted on 2026-11-13 and every edge pod was
      # refused.
      { name = "EDGE_IMAGE", value = local.cloud_edge.image },
      { name = "OAUTH2_PROXY_IMAGE", value = local.cloud_oauth2_proxy.image },
      # Tailnet Grants (cloud spec 001-grants, BD24): the tailscale image of
      # the tailnet container, the one cloud_pod_rules pins
      # (local.cloud_tailnet in access_rules.tf).
      { name = "TAILNET_IMAGE", value = local.cloud_tailnet.image },
      # B22: the psql toolbox image, the one cloud-managed-toolbox-job pins.
      { name = "TOOLBOX_POSTGRES_IMAGE", value = local.cloud_toolbox.images.postgres },
      # B28: the Postgres task Jobs' image, the one cloud-pg-task pins.
      # Renovate bumped that pin on 2026-11-18 and 2026-11-19 while Cloud
      # still ran its own copy, and every task's Job was refused.
      { name = "PG_TASK_IMAGE", value = local.cloud_pg_task.image },
      # B26: Garage, for Buckets. The admin API creates buckets, keys and
      # quotas and reads usage; Apps get the S3 address. The restore Jobs
      # run the image and uid cloud-bucket-task pins (access_rules.tf).
      { name = "GARAGE_ADMIN_URL", value = local.cloud_garage.admin_url },
      { name = "GARAGE_S3_URL", value = local.cloud_garage.s3_url },
      { name = "BUCKET_TASK_IMAGE", value = local.cloud_bucket_task.image },
      { name = "BUCKET_TASK_UID", value = tostring(local.cloud_bucket_task.uid) },
      # Error reports (plan 2026-12-05-zero-setup-error-reports): GlitchTip's
      # API for the two projects per App, in org cloud and team apps
      # (stacks/glitchtip cloud_org.tf), and the ingest proxy the Apps'
      # server DSNs name. Browser DSNs use the App's own host, /_t/x/.
      { name = "GLITCHTIP_API_URL", value = "http://glitchtip.glitchtip.svc.cluster.local" },
      { name = "GLITCHTIP_ORG", value = "cloud" },
      { name = "GLITCHTIP_TEAM", value = "apps" },
      { name = "GLITCHTIP_INGEST_URL", value = local.cloud_glitchtip_ingest.url },
      # B09: OpenTofu state encryption. The passphrase is read from Vault
      # secret/cloud/state-key by the reconciler itself, never as a file.
      # false since 2026-11-17: every Project state was rewritten encrypted
      # (runbook, "State encryption key"), so tofu now refuses plain state.
      { name = "RECONCILE_STATE_READ_UNENCRYPTED", value = "false" },
      # B24: reconcile workers, each on another Project. Two need
      # cloud_provisioner CONNECTION LIMIT 10 (stacks/dbaas, B15, applied
      # 2026-11-16). "1" is the rollback.
      { name = "RECONCILER_WORKERS", value = "2" },
      # Notifications (cloud B04, notifySettings()). Submission with
      # STARTTLS, the certificate checked against this name; inside the
      # cluster it resolves to pfSense (10.0.20.1), whose HAProxy passes
      # 587 to the mailserver. The account is in secret/platform
      # mailserver_accounts (runbook, "Notifications").
      { name = "SMTP_HOST", value = "mail.viktorbarzin.me" },
      { name = "SMTP_PORT", value = "587" },
      { name = "SMTP_USERNAME", value = "cloud@viktorbarzin.me" },
      { name = "NOTIFY_FROM", value = "Cloud <cloud@viktorbarzin.me>" },
      { name = "CLOUD_CONSOLE_URL", value = "https://cloud.viktorbarzin.me" },
      # The home WAN address, as the console has it: webhooks to it are
      # refused, since from inside it leads back to the homelab's edge.
      { name = "CLOUD_OUTBOUND_IPV4", value = var.public_ip },
      # The size pass every minute (code default 10 min), so a Postgres at
      # 80% sends storage_high within P67's 2 minutes. Each pass is one
      # pg_database_size per Project database.
      { name = "RECONCILE_DATABASE_SIZE_SECONDS", value = "60" },
      # B36's switch, var.image_prune above.
      { name = "RECONCILE_IMAGE_PRUNE", value = var.image_prune },
      # Grants (cloud spec 001-grants): the Homelab Service list the render
      # reads Grant destinations from (local.cloud_homelab_services_file).
      { name = "HOMELAB_SERVICES_FILE", value = local.cloud_homelab_services_file },
      # App sign-in (cloud spec 002-app-sign-in, BD2): Authentik's own
      # in-cluster address, from the locals the admission policies and the
      # egress floor read (local.cloud_authentik_sign_in in access_rules.tf),
      # so the hostAliases entry Cloud renders is the one cloud-managed-pod
      # admits and the Project policy's Allow names the pods the floor
      # passes. The address is Service authentik-sign-in's pinned cluster IP
      # (stacks/authentik modules/authentik/sign-in-address.tf); the
      # selector and port are its pods' and their target port, since Calico
      # checks egress after kube-proxy. Cloud's defaults name the same
      # namespace, address and port; the selector here adds the component
      # label.
      { name = "AUTHENTIK_ADDRESS", value = local.cloud_authentik_sign_in.address },
      { name = "AUTHENTIK_SIGN_IN_NAMESPACE", value = local.cloud_authentik_sign_in.namespace },
      { name = "AUTHENTIK_SIGN_IN_POD_SELECTOR", value = local.cloud_authentik_sign_in.pod_selector },
      { name = "AUTHENTIK_SIGN_IN_PORT", value = tostring(local.cloud_authentik_sign_in.port) },
      # The authorization flow of every App's own provider: stacks/authentik
      # app-signup.tf's cloud-app-authorization, which holds the consent
      # stages and, for an App in signUp open, cloud-app-join-confirmed, the
      # stage policy that adds a stranger the application bindings admitted
      # to the App's Users group. Cloud's default is the stock explicit-consent flow, which has
      # no join stage, so it must be set here. The other names the
      # reconciler resolves (signing key, email mapping, invalidation flow)
      # equal Cloud's defaults; tests/cloud-deploy.test.sh checks all four
      # against the Authentik objects infra declares.
      { name = "AUTHENTIK_AUTHORIZATION_FLOW", value = "cloud-app-authorization" },
      # Spec 003-app-sources: the same list as the console's
      # (local.cloud_image_registries).
      { name = "IMAGE_REGISTRIES", value = join(",", local.cloud_image_registries) },
    ],
    [for name, f in local.cloud_reconciler_files : { name = "${name}_FILE", value = "${f.mount}/${f.key}" }],
  )
}
