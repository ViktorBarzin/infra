include "root" {
  path = find_in_parent_folders()
}

dependency "infra" {
  config_path  = "../infra"
  skip_outputs = true
}

# The module's Secrets are ExternalSecrets (modules/dbaas/external_secrets.tf),
# so ESO and its vault-kv store must exist first.
dependency "external-secrets" {
  config_path  = "../external-secrets"
  skip_outputs = true
}
