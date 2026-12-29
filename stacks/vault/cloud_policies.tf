# Vault access for Cloud (Cloud v1 plan in the cloud repo, "How do App pods
# get secrets?"). Locals only, so tests/cloud-access.test.sh can load the exact
# policy text into a dev Vault wired to a bare Kubernetes API server. The
# resources that use them are in cloud.tf. The Grant source paths come from
# the Homelab Service lists (homelab_lists.tf, which reads
# modules/cloud_homelab_services); a test that evaluates this file copies
# that module's lists.tf next to it (BD14).
#
# Paths (the M2 contract, point 6):
#   secret/cloud/system         written by Terraform
#                               (stacks/authentik/cloud-apps.tf): the shared
#                               Authentik client for private Apps
#                               (cloud_apps_client_id, cloud_apps_client_secret)
#                               and ghcr_pull_token, plus M5 keys Viktor writes
#                               by hand and Terraform carries over (App secrets
#                               key pair, build tokens). The reconciler reads it and
#                               cannot change it; no Project's SecretStore can
#                               read it, since it sits outside every p-* tree.
#   secret/cloud/inviter        written by Terraform
#                               (stacks/authentik/cloud-inviter.tf): the
#                               cloud-inviter token, which may only create
#                               guest invitations. Cloud's console reads it
#                               through its own ExternalSecret (ESO's reader
#                               role); the reconciler's policy below and the
#                               cloud-project policy do not reach it.
#   secret/cloud/state-key      written by hand (docs/runbooks/cloud.md, "State
#                               encryption key"): the passphrase that
#                               encrypts every Project's OpenTofu state
#                               (cloud backlog B09). Of the workload
#                               policies only the reconciler's reads it:
#                               every broad secret/data/* reader in main.tf
#                               denies it (tests/cloud-state-key.test.sh).
#                               Nothing writes it but an Operator.
#   secret/cloud/<namespace>/<service>
#                               a Service's secrets: an App's own (created empty
#                               by the reconciler, filled through Cloud's API)
#                               or a Postgres Service's credentials.
#   secret/cloud/<namespace>/_cloud/...
#                               Cloud's own entries for the Project:
#                               _cloud/registry (the pull token),
#                               _cloud/oauth2-proxy/<app> (the App's cookie
#                               secret, made by Cloud's modules/app),
#                               _cloud/sign-in-<app> (cloud spec 002),
#                               _cloud/bucket-<service> (cloud B26) and
#                               _cloud/grants-<service> (cloud spec 001).
#                               A Service name starts with a letter, so it
#                               never collides. A Bucket's key is written by
#                               the reconciler, read by the Project's
#                               SecretStore and by Cloud's console (policy
#                               cloud-console-buckets below). The paths
#                               below already cross '/', so the
#                               oauth2-proxy/ folder needs no policy change.
#   secret/cloud/garage         written by Terraform (stacks/garage): Garage's
#                               admin token, which only Cloud's reconciler
#                               gets, through ExternalSecret
#                               cloud-reconciler-garage (ESO's reader role).
#                               Neither Cloud policy here reaches it.
# <namespace> is p-<project>. The reconciler writes only under p-*; each
# namespace's SecretStore reads only its own tree. Both trees are owned by
# Cloud, not this repo (AGENTS.md, "Cloud-owned objects"), except
# secret/cloud/system and secret/cloud/inviter.
#   secret/<grant source>       (Cloud spec 001-grants, I2) the credentials
#                               path of each Homelab Service and each
#                               grantable Vault path in the lists. The
#                               reconciler reads it and copies the keys an
#                               approved Grant names into the Project's own
#                               tree; it never writes there.

locals {
  # Kubernetes auth role cloud-reconciler (service account cloud-reconciler in
  # namespace cloud). Write on the Project trees (secret/cloud/p-*), read on
  # secret/cloud/system, on the state encryption key secret/cloud/state-key
  # and on its two database credentials, nothing else: no policy, auth role
  # or other secret path. It deletes through the metadata
  # path (delete_all_versions in Cloud's modules). `patch` (M5): App secrets
  # are written as KV v2 merge patches, so the keys a write does not name
  # stay. Only on the Project trees; secret/cloud/system stays read-only.
  # The policy cloud.tf applies is this text and the Grant source reads below
  # (cloud_reconciler_policy).
  cloud_reconciler_base_policy = <<-EOT
    path "secret/data/cloud/p-*" {
      capabilities = ["create", "read", "update", "patch", "delete"]
    }
    path "secret/metadata/cloud/p-*" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/data/cloud/system" {
      capabilities = ["read"]
    }
    path "secret/metadata/cloud/system" {
      capabilities = ["read"]
    }
    path "secret/data/cloud/state-key" {
      capabilities = ["read"]
    }
    path "database/static-creds/pg-cloud-provisioner" {
      capabilities = ["read"]
    }
    path "database/static-creds/pg-cloud-state" {
      capabilities = ["read"]
    }
  EOT

  # Grant sources (Cloud spec 001-grants, I2): the reconciler copies the keys
  # of each approved homelab or vault Grant from its source path into the
  # Project's own tree, so it reads the credentials path of every Homelab
  # Service and every grantable Vault path, and nothing broader. Each is a
  # plain KV path under secret/, so a list entry widens the policy by that one
  # path: a glob, a "+" or an empty segment fails this evaluation. Cloud's own
  # tree secret/cloud/ is never a source: the reconciler already reads
  # secret/cloud/system and the state key, and a list entry there would let a
  # Grant copy them into a Project.
  cloud_reconciler_grant_source_paths = [
    for path in sort(distinct(concat(
      [for s in values(local.cloud_homelab_services) : s.credentials.path if try(s.credentials.path, null) != null],
      keys(local.cloud_grantable_vault_paths),
    ))) :
    can(regex("^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*$", path)) && !startswith("${path}/", "cloud/")
    ? path
    : tobool("Grant source secret/${path} is refused: a source is one plain KV path outside secret/cloud/, with no glob")
  ]

  cloud_reconciler_grant_reads_policy = join("", [
    for path in local.cloud_reconciler_grant_source_paths : <<-EOT
      path "secret/data/${path}" {
        capabilities = ["read"]
      }
      path "secret/metadata/${path}" {
        capabilities = ["read"]
      }
    EOT
  ])

  # The cloud-reconciler policy (cloud.tf). With no Grant source it is the
  # base text unchanged.
  cloud_reconciler_policy = "${local.cloud_reconciler_base_policy}${local.cloud_reconciler_grant_reads_policy}"

  # Kubernetes auth role cloud-project: one templated policy for every Project.
  # The token of service account cloud-secrets in namespace p-x reads
  # secret/cloud/p-x/* (its Services' entries and its _cloud/ entries; the
  # glob crosses "/") and nothing else. The namespace comes from the
  # Kubernetes auth alias metadata that Vault filled in at login, so a pod
  # cannot choose it. cloud.tf replaces @@KUBERNETES_ACCESSOR@@ with the
  # accessor of the kubernetes auth mount.
  cloud_project_policy_template = <<-EOT
    path "secret/data/cloud/{{identity.entity.aliases.@@KUBERNETES_ACCESSOR@@.metadata.service_account_namespace}}/*" {
      capabilities = ["read"]
    }
  EOT

  # Kubernetes auth role cloud-console-buckets (service account cloud-console
  # in namespace cloud; cloud B26b). `cloud bucket ls`, `cp` and `rm` run in
  # the console with the Bucket's own key, never Garage's admin token, so the
  # console reads each Project's Bucket entries and nothing else: no App
  # secret, no Postgres entry, no other _cloud/ entry, no secret/cloud/system.
  # `+` matches one path segment (the namespace); the trailing glob is a
  # prefix match on the last segment.
  cloud_console_buckets_policy = <<-EOT
    path "secret/data/cloud/+/_cloud/bucket-*" {
      capabilities = ["read"]
    }
  EOT

  # Which namespaces may log in to cloud-project. Vault reads the namespace's
  # labels at login, so it needs `get` on namespaces (vault_namespace_reader).
  cloud_project_namespace_selector = jsonencode({
    matchLabels = { "cloud.viktorbarzin.me/managed" = "true" }
  })

  # Bound to the vault service account. The kubernetes auth mount uses
  # Vault's own pod token (disable_local_ca_jwt = false) both to review login
  # tokens and to read the namespace for bound_service_account_namespace_selector.
  # Without this rule, every cloud-project login fails.
  vault_namespace_reader_rules = [
    { api_groups = [""], resources = ["namespaces"], verbs = ["get"] },
  ]
}
