output "vault_path" {
  description = "Path of the key under the secret/ mount (remoteRef key of an ExternalSecret). Null when retrieve_key is false."
  value       = local.vault_path
}

output "vault_field" {
  description = "Field of the key at vault_path."
  value       = var.vault_field
}

output "key_version" {
  description = "Changes whenever a new key is written to Vault. Put it in the consumer ExternalSecret's force-sync annotation. Null when retrieve_key is false."
  value       = one(terraform_data.key[*].id)
}

output "identifier" {
  value = var.identifier
}
