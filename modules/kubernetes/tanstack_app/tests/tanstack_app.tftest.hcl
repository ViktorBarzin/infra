# tofu test, offline (every provider mocked). From this directory:
#   tofu init -backend=false && tofu test
# Checks what the module renders for the inputs a new app is most likely to
# change, and that the default rendering (the one tasks relies on) holds.
mock_provider "kubernetes" {}
mock_provider "authentik" {
  mock_resource "authentik_provider_oauth2" { defaults = { id = "1" } }
}
mock_provider "vault" {}
# Fixed ids: OpenTofu's mock gives a data source a new random id each time it
# is read, so the property_mappings assertions compare against fixed ones.
override_data {
  target = data.authentik_property_mapping_provider_scope.openid
  values = { id = "scope-openid" }
}
override_data {
  target = data.authentik_property_mapping_provider_scope.profile
  values = { id = "scope-profile" }
}
override_data {
  target = data.authentik_property_mapping_provider_scope.email
  values = { id = "scope-email" }
}
override_data {
  target = data.authentik_property_mapping_provider_scope.offline_access
  values = { id = "scope-offline-access" }
}
# tofu test cannot mock an ephemeral resource, so the token modules, which
# read the Authentik admin token ephemerally, are replaced by their outputs.
override_module {
  target  = module.membership_reader_token
  outputs = { vault_path = "generated/authentik/tokens/svc-demo-one-reader", vault_field = "key", key_version = "v1", identifier = "svc-demo-one-reader" }
}
override_module {
  target  = module.signup.module.approver_token
  outputs = { vault_path = "generated/authentik/tokens/svc-demo-one-approver", vault_field = "key", key_version = "v1", identifier = "svc-demo-one-approver" }
}
mock_provider "cloudflare" {}
mock_provider "kubectl" {}

variables {
  name             = "demo-one"
  display_name     = "Demo One"
  image            = "ghcr.io/viktorbarzin/demo-one"
  image_tag        = "latest"
  postgresql_host  = "pg.example"
  tls_secret_name  = "tls"
  admin_user_pks   = [7]
  kube_config_path = "/repo/config"
  restart_group = {
    group          = "3-nice-to-have"
    class          = "nice-to-have"
    gpu_class      = "nice-to-have-gpu"
    hub            = false
    ns_labels      = { "restart-group" = "3-nice-to-have" }
    ns_annotations = {}
  }
}

run "defaults" {
  command = plan
  assert {
    condition     = [for e in kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].env : e.name] == ["DATABASE_URL", "DATABASE_PASSWORD_FILE", "NODE_ENV", "PUBLIC_ORIGINS", "OIDC_DISCOVERY_URL", "AUTHENTIK_API_URL", "AUTH_USERS_GROUP", "AUTH_ADMINS_GROUP", "SENTRY_DSN", "SENTRY_BROWSER_DSN"]
    error_message = "default env changed"
  }
  assert {
    condition     = kubernetes_deployment.this.wait_for_rollout == false
    error_message = "wait_for_rollout"
  }
  assert {
    condition     = length(kubernetes_deployment.this.spec[0].template[0].spec[0].image_pull_secrets) == 0
    error_message = "no pull secrets by default"
  }
  assert {
    condition     = local.db_name == "demo_one"
    error_message = "db name"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].priority_class_name == "nice-to-have"
    error_message = "the pod template names its class, so a pod created while Kyverno is down still gets it"
  }
  assert {
    condition     = kubernetes_namespace.this.metadata[0].labels["restart-group"] == "3-nice-to-have"
    error_message = "restart-group label comes from restart_group"
  }
}

run "ports_signup_pullsecret" {
  command = plan
  variables {
    http_port          = 8080
    metrics_port       = 9100
    signup_mode        = "open"
    image_pull_secrets = ["ghcr-credentials"]
  }
  assert {
    condition     = [for e in kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].env : "${e.name}=${e.value}" if contains(["PORT", "METRICS_PORT", "SIGNUP_MODE"], e.name)] == ["PORT=8080", "METRICS_PORT=9100", "SIGNUP_MODE=open"]
    error_message = "settings env"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].image_pull_secrets[0].name == "ghcr-credentials"
    error_message = "pull secret"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].readiness_probe[0].http_get[0].port == "8080"
    error_message = "probe port"
  }
}

run "request_mode_needs_an_admin" {
  command = plan
  variables {
    admin_user_pks = []
  }
  expect_failures = [authentik_group.admins]
}

run "open_mode_without_admins_is_fine" {
  command = plan
  variables {
    admin_user_pks = []
    signup_mode    = "open"
  }
}

run "no_volumes_by_default" {
  command = plan
  assert {
    condition     = length(kubernetes_deployment.this.spec[0].template[0].spec[0].volume) == 1
    error_message = "only the db-password volume by default"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].security_context[0].fs_group_change_policy == null
    error_message = "fs_group_change_policy unset by default, so existing apps render unchanged"
  }
}

run "nfs_volume_mounts_without_rechowning" {
  command = plan
  variables {
    volumes = [{ name = "data", claim_name = "demo-one-data", mount_path = "/data", read_only = false }]
  }
  assert {
    condition     = [for v in kubernetes_deployment.this.spec[0].template[0].spec[0].volume : v.name] == ["db-password", "data"]
    error_message = "the data volume is added after db-password"
  }
  assert {
    condition     = one([for v in kubernetes_deployment.this.spec[0].template[0].spec[0].volume : v.persistent_volume_claim[0].claim_name if v.name == "data"]) == "demo-one-data"
    error_message = "claim name"
  }
  assert {
    condition     = one([for m in kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].volume_mount : m.mount_path if m.name == "data"]) == "/data"
    error_message = "mount path"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].security_context[0].fs_group_change_policy == "OnRootMismatch"
    error_message = "OnRootMismatch, or the kubelet re-owns every file on the volume at each pod start"
  }
}

run "config_map_volume_mounts_read_only" {
  command = plan
  variables {
    config_map_volumes = [{ name = "lists", config_map = "demo-one-lists", mount_path = "/etc/demo/lists" }]
  }
  assert {
    condition     = one([for v in kubernetes_deployment.this.spec[0].template[0].spec[0].volume : v.config_map[0].name if v.name == "lists"]) == "demo-one-lists"
    error_message = "the ConfigMap volume names the ConfigMap"
  }
  assert {
    condition     = one([for m in kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].volume_mount : m.read_only if m.name == "lists"]) == true
    error_message = "a ConfigMap is mounted read-only"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].security_context[0].fs_group_change_policy == null
    error_message = "a ConfigMap volume alone leaves fs_group_change_policy unset"
  }
}

run "secret_env_reads_single_keys_and_restarts_on_change" {
  command = plan
  variables {
    error_reports = false
    secret_env = [
      { name = "TELEMETRY_WRITE_KEY", secret = "demo-one-telemetry", key = "write_key" },
      { name = "SENTRY_DSN", secret = "demo-one-telemetry", key = "sentry_dsn", optional = false },
    ]
  }
  assert {
    condition     = [for e in kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].env : e.name if e.value_from != null && length(e.value_from) > 0] == ["TELEMETRY_WRITE_KEY", "SENTRY_DSN"]
    error_message = "secret env comes after the plain env, in order"
  }
  assert {
    condition     = [for e in kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].env : "${e.value_from[0].secret_key_ref[0].name}/${e.value_from[0].secret_key_ref[0].key}/${e.value_from[0].secret_key_ref[0].optional}" if e.value_from != null && length(e.value_from) > 0] == ["demo-one-telemetry/write_key/true", "demo-one-telemetry/sentry_dsn/false"]
    error_message = "secret_key_ref name, key and optional (default true)"
  }
  assert {
    condition     = contains(split(",", kubernetes_deployment.this.metadata[0].annotations["secret.reloader.stakater.com/reload"]), "demo-one-telemetry")
    error_message = "Reloader restarts the pod when the telemetry Secret changes"
  }
}

run "no_service_account_by_default" {
  command = plan
  assert {
    condition     = length(kubernetes_service_account.this) == 0
    error_message = "no service account unless asked for, so existing apps render unchanged"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].automount_service_account_token == null || kubernetes_deployment.this.spec[0].template[0].spec[0].automount_service_account_token == true
    error_message = "the pod spec keeps the provider default"
  }
}

run "own_service_account_with_api_token" {
  command = plan
  variables {
    service_account = { name = "demo-one-console", automount_token = true }
  }
  assert {
    condition     = kubernetes_service_account.this[0].metadata[0].name == "demo-one-console"
    error_message = "service account name"
  }
  assert {
    condition     = kubernetes_service_account.this[0].automount_service_account_token == true
    error_message = "service account mounts its token"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].service_account_name == "demo-one-console"
    error_message = "the pod runs as the module's service account"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].automount_service_account_token == true
    error_message = "the pod mounts the token"
  }
}

run "own_service_account_without_token_by_default" {
  command = plan
  variables {
    service_account = { name = "demo-one" }
  }
  assert {
    condition     = kubernetes_service_account.this[0].automount_service_account_token == false
    error_message = "no token unless asked for"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].automount_service_account_token == false
    error_message = "the pod mounts no token"
  }
}

run "managed_email_mapping_by_default" {
  command = plan
  assert {
    condition     = length(authentik_provider_oauth2.this.property_mappings) == 4 && contains(authentik_provider_oauth2.this.property_mappings, data.authentik_property_mapping_provider_scope.email.id)
    error_message = "openid, profile, Authentik's managed scope-email and offline_access"
  }
}

run "own_email_mapping_replaces_the_managed_one" {
  command = plan
  variables {
    email_scope_mapping_id = "custom-email-mapping"
  }
  assert {
    condition     = length(authentik_provider_oauth2.this.property_mappings) == 4 && contains(authentik_provider_oauth2.this.property_mappings, "custom-email-mapping")
    error_message = "the app's own email mapping takes the managed one's place"
  }
  assert {
    condition     = !contains(authentik_provider_oauth2.this.property_mappings, data.authentik_property_mapping_provider_scope.email.id)
    error_message = "the managed scope-email is not sent beside the app's own"
  }
}

# Cloud spec 002-app-sign-in, infra item 7: app-kit re-checks membership
# from the person's own refresh token, so every app's provider issues one.
run "refresh_token_and_offline_access_for_every_app" {
  command = plan
  assert {
    condition     = contains(authentik_provider_oauth2.this.property_mappings, "scope-offline-access")
    error_message = "the offline_access mapping makes Authentik issue a refresh token"
  }
  assert {
    condition     = tolist(authentik_provider_oauth2.this.grant_types) == tolist(["authorization_code", "refresh_token"])
    error_message = "the refresh_token grant is added to the app's own grant types"
  }
}

run "refresh_token_grant_is_not_doubled" {
  command = plan
  variables {
    grant_types = ["authorization_code", "refresh_token", "urn:ietf:params:oauth:grant-type:device_code"]
  }
  assert {
    condition     = tolist(authentik_provider_oauth2.this.grant_types) == tolist(["authorization_code", "refresh_token", "urn:ietf:params:oauth:grant-type:device_code"])
    error_message = "an app that already lists refresh_token keeps one copy, in its own order"
  }
}

# The membership reader goes only once each app runs the app-kit release that
# re-checks from the refresh token (Cloud spec 002, at migration).
run "membership_reader_stays" {
  command = plan
  assert {
    condition     = authentik_user.membership_reader.username == "svc-demo-one-reader" && authentik_rbac_permission_role.reader_view_user.permission == "authentik_core.view_user"
    error_message = "the membership reader account, role and token stay until each app moves"
  }
}

run "recreate_one_pod_no_hook_no_budget_by_default" {
  command = plan
  assert {
    condition     = kubernetes_deployment.this.spec[0].replicas == "1" && kubernetes_deployment.this.spec[0].strategy[0].type == "Recreate"
    error_message = "one pod, Recreate, as before"
  }
  assert {
    condition     = length(kubernetes_deployment.this.spec[0].strategy[0].rolling_update) == 0
    error_message = "no rolling_update block with Recreate"
  }
  assert {
    condition     = length(kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].lifecycle) == 0
    error_message = "no preStop hook by default, so existing apps render unchanged"
  }
  assert {
    condition     = length(kubernetes_pod_disruption_budget_v1.this) == 0
    error_message = "no PodDisruptionBudget by default"
  }
  assert {
    condition     = length(kubernetes_deployment.this.spec[0].template[0].spec[0].affinity) == 0
    error_message = "no affinity with one pod"
  }
}

run "two_pods_rolling_one_at_a_time" {
  command = plan
  variables {
    replicas               = 2
    strategy               = "RollingUpdate"
    pre_stop_sleep_seconds = 10
    min_available          = 1
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].replicas == "2" && kubernetes_deployment.this.spec[0].strategy[0].type == "RollingUpdate"
    error_message = "two pods, RollingUpdate"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].strategy[0].rolling_update[0].max_surge == "1" && kubernetes_deployment.this.spec[0].strategy[0].rolling_update[0].max_unavailable == "0"
    error_message = "surge one, remove none until it is Ready"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].lifecycle[0].pre_stop[0].exec[0].command == tolist(["/usr/local/bin/bun", "-e", "await Bun.sleep(10000)"])
    error_message = "preStop sleeps 10 s with bun (distroless has no sleep)"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].readiness_probe[0].http_get[0].path == "/healthz"
    error_message = "a new pod takes traffic only once the server answers"
  }
  assert {
    condition     = kubernetes_pod_disruption_budget_v1.this[0].spec[0].min_available == "1" && kubernetes_pod_disruption_budget_v1.this[0].spec[0].selector[0].match_labels == kubernetes_deployment.this.spec[0].selector[0].match_labels
    error_message = "the budget keeps one of the Deployment's own pods"
  }
  assert {
    condition     = kubernetes_deployment.this.spec[0].template[0].spec[0].affinity[0].pod_anti_affinity[0].preferred_during_scheduling_ignored_during_execution[0].pod_affinity_term[0].topology_key == "kubernetes.io/hostname" && kubernetes_deployment.this.spec[0].template[0].spec[0].affinity[0].pod_anti_affinity[0].preferred_during_scheduling_ignored_during_execution[0].pod_affinity_term[0].label_selector[0].match_labels == kubernetes_deployment.this.spec[0].selector[0].match_labels
    error_message = "the two pods prefer different nodes"
  }
}

run "budget_must_leave_a_pod_to_evict" {
  command = plan
  variables {
    replicas      = 2
    min_available = 2
  }
  expect_failures = [var.min_available]
}

run "unknown_strategy_is_refused" {
  command = plan
  variables {
    strategy = "Rolling"
  }
  expect_failures = [var.strategy]
}

run "default_rate_limit_by_default" {
  command = plan
  assert {
    condition     = length(kubernetes_manifest.rate_limit) == 0
    error_message = "no own limiter by default"
  }
  assert {
    condition     = local.ingress_middlewares == tolist(["traefik-strip-auth-headers@kubernetescrd"])
    error_message = "default middlewares changed"
  }
}

run "own_rate_limit_keys_on_the_client_after_real_ip" {
  command = plan
  variables {
    ingress = { rate_limit = { average = 100, burst = 1000 } }
  }
  assert {
    condition     = kubernetes_manifest.rate_limit[0].manifest.metadata.name == "demo-one-rate-limit"
    error_message = "limiter name"
  }
  assert {
    condition     = kubernetes_manifest.rate_limit[0].manifest.spec.rateLimit.average == 100 && kubernetes_manifest.rate_limit[0].manifest.spec.rateLimit.burst == 1000
    error_message = "limiter numbers"
  }
  assert {
    condition     = kubernetes_manifest.rate_limit[0].manifest.spec.rateLimit.sourceCriterion.requestHeaderName == "X-Client-Prefix"
    error_message = "limiter key"
  }
  assert {
    condition     = local.ingress_middlewares == tolist(["traefik-real-ip@kubernetescrd", "demo-one-demo-one-rate-limit@kubernetescrd", "traefik-strip-auth-headers@kubernetescrd"])
    error_message = "real-ip, then the limiter, then the rest"
  }
}

run "error_reports_by_default" {
  command = plan
  assert {
    condition     = length(terraform_data.error_projects) == 1 && terraform_data.error_projects[0].triggers_replace == { name = "demo-one", host = "demo-one.viktorbarzin.me" }
    error_message = "the projects are made once per name and host"
  }
  assert {
    condition     = kubernetes_manifest.error_reports[0].manifest.metadata.name == "demo-one-errors"
    error_message = "the DSNs come in their own ExternalSecret, so a missing DSN never blocks the auth Secret"
  }
  assert {
    condition     = [for d in kubernetes_manifest.error_reports[0].manifest.spec.data : "${d.secretKey}=${d.remoteRef.key}/${d.remoteRef.property}"] == ["SENTRY_BROWSER_DSN=glitchtip/dsn_demo-one", "SENTRY_DSN=glitchtip/dsn_demo-one_server"]
    error_message = "browser DSN from dsn_<name>, server DSN from dsn_<name>_server in secret/glitchtip"
  }
  assert {
    condition     = [for e in kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].env : "${e.name}=${e.value_from[0].secret_key_ref[0].name}/${e.value_from[0].secret_key_ref[0].key}/${e.value_from[0].secret_key_ref[0].optional}" if e.value_from != null && length(e.value_from) > 0] == ["SENTRY_DSN=demo-one-errors/SENTRY_DSN/true", "SENTRY_BROWSER_DSN=demo-one-errors/SENTRY_BROWSER_DSN/true"]
    error_message = "both DSNs are optional, so the pod starts without them"
  }
  assert {
    condition     = contains(split(",", kubernetes_deployment.this.metadata[0].annotations["secret.reloader.stakater.com/reload"]), "demo-one-errors")
    error_message = "Reloader restarts the pod when a DSN changes"
  }
}

run "error_reports_use_the_app_host" {
  command = plan
  variables {
    host = "other.example.org"
  }
  assert {
    condition     = terraform_data.error_projects[0].triggers_replace.host == "other.example.org"
    error_message = "the browser DSN points at the host the app serves"
  }
}

run "error_reports_off" {
  command = plan
  variables {
    error_reports = false
  }
  assert {
    condition     = length(terraform_data.error_projects) == 0 && length(kubernetes_manifest.error_reports) == 0
    error_message = "no projects and no ExternalSecret"
  }
  assert {
    condition     = !contains([for e in kubernetes_deployment.this.spec[0].template[0].spec[0].container[0].env : e.name], "SENTRY_DSN")
    error_message = "no SENTRY_DSN from the module"
  }
}

run "own_sentry_env_is_refused_with_error_reports" {
  command = plan
  variables {
    secret_env = [{ name = "SENTRY_DSN", secret = "demo-one-telemetry", key = "sentry_dsn" }]
  }
  expect_failures = [var.error_reports]
}

run "own_sentry_extra_env_is_refused_with_error_reports" {
  command = plan
  variables {
    extra_env = [{ name = "SENTRY_BROWSER_DSN", value = "https://k@example.org/1" }]
  }
  expect_failures = [var.error_reports]
}

run "own_sentry_app_secret_env_is_refused_with_error_reports" {
  command = plan
  variables {
    app_secret_env = { SENTRY_DSN = "sentry_dsn" }
  }
  expect_failures = [var.error_reports]
}

run "no_access_request_policy_by_default" {
  command = plan
  assert {
    condition     = length(authentik_policy_binding.access_request) == 0
    error_message = "no access-request binding unless the app asks for one, so other apps plan unchanged"
  }
  assert {
    condition     = module.signup.existing_account_policy_id == null
    error_message = "no access-request policy by default"
  }
}

run "access_request_policy_bound_with_a_state_prefix" {
  command = plan
  variables {
    existing_account_state_prefix = "request."
  }
  assert {
    condition     = length(authentik_policy_binding.access_request) == 1
    error_message = "one access-request binding"
  }
  assert {
    condition     = authentik_policy_binding.access_request[0].order == 4 && authentik_policy_binding.access_request[0].group == null
    error_message = "the binding is a policy binding at order 4, after the group bindings"
  }
}
