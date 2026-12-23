# Vault roles for Cloud's vaultRole Grants (Cloud spec 001-grants, I17,
# D38). A vaultRole Grant gives one Service of one Project a Vault role, write
# included, so its pods log in with their own Kubernetes service account
# instead of receiving copied values.
#
# Each entry of cloud_grantable_vault_roles (homelab_lists.tf, from
# modules/cloud_homelab_services/lists.tf) is one Kubernetes auth role, bound
# to exactly one namespace p-<project> and one ServiceAccount
# grant-<service> (build decision BD4): Cloud renders that ServiceAccount only
# for the Service that holds the approved Grant, with a projected token of
# audience "vault" (600 s) mounted only in that Service's main container. So
# another Service of the Project, or another Project, cannot log in to the
# role. Only an Operator's Project may hold such a Grant; Cloud checks that,
# and the list publishes each role's Project and Service so Cloud refuses it
# anywhere else (vault_role_not_for_project).
#
# A role here is a copy of an existing role for the Service that moves to
# Cloud. The original keeps serving the app where it runs today until its
# migration: the first entry, cloud-ha-fleet-ops, carries the policy of
# ha-fleet-ops (ha_fleet.tf), whose binding to namespace ha-fleet-ops is left
# as it is.

resource "vault_kubernetes_auth_backend_role" "cloud_grantable" {
  for_each = local.cloud_grantable_vault_roles

  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = each.key
  bound_service_account_names      = [each.value.serviceAccount]
  bound_service_account_namespaces = [each.value.namespace]
  # The token Cloud projects has audience "vault"; a token for the API server
  # (the clusterRead or tailnet token of the same ServiceAccount) is refused.
  audience       = "vault"
  token_policies = each.value.policies
  token_ttl      = each.value.tokenTtlSeconds
  token_max_ttl  = each.value.tokenTtlSeconds

  lifecycle {
    precondition {
      condition     = each.value.namespace == "p-${each.value.project}" && each.value.serviceAccount == "grant-${each.value.service}"
      error_message = "Vault role ${each.key} must be bound to namespace p-<project> and ServiceAccount grant-<service> of its own entry."
    }
    precondition {
      condition     = each.value.authPath == vault_auth_backend.kubernetes.path
      error_message = "Vault role ${each.key} names auth path ${each.value.authPath}; Cloud's pods log in at ${vault_auth_backend.kubernetes.path}."
    }
    # A Grant never carries Cloud's own rights or Vault's root.
    precondition {
      condition     = length(each.value.policies) > 0 && length(setintersection(toset(each.value.policies), toset(["root", "cloud-reconciler", "cloud-project", "cloud-console-buckets"]))) == 0
      error_message = "Vault role ${each.key} must name at least one policy, and never root or a cloud-* policy."
    }
  }
}
