output "vault_path" {
  description = "Full KV path, for vault kv get and for ExternalSecrets elsewhere (remoteRef key = path)."
  value       = "secret/${var.path}"
}

output "path" {
  description = "Path under the secret/ mount."
  value       = var.path
}

output "secret_name" {
  description = "Name of the Secret the ExternalSecret writes, or null without one."
  value       = local.target_name
}
