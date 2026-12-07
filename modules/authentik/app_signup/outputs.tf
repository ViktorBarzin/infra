output "group_id" {
  description = "pk of the app's member group: bind the application to it, and use it in the add_user call."
  value       = authentik_group.users.id
}

output "group_name" {
  value = authentik_group.users.name
}

output "approver_username" {
  description = "Request mode: the approver service account. Null in open mode."
  value       = one(authentik_user.approver[*].username)
}

output "approver_token_vault_path" {
  description = "Request mode: where Vault holds the approver's API token (path under the secret/ mount, field approver_token_vault_field). Copy it into the app's namespace with an ExternalSecret, as stacks/tv/members.tf does. Null in open mode."
  value       = one(module.approver_token[*].vault_path)
}

output "approver_token_vault_field" {
  value = one(module.approver_token[*].vault_field)
}

output "approver_token_version" {
  description = "Request mode: changes when a new approver token is written to Vault; for the ExternalSecret's force-sync annotation. Null in open mode."
  value       = one(module.approver_token[*].key_version)
}

output "existing_account_policy_id" {
  description = "Request mode with existing_account_state_prefix: the access-request policy. Bind it to the application next to its group bindings (policy_engine_mode \"any\"); app-access-guard.tf in the authentik stack accepts it by its name, \"<app_slug>-access-request\". Null otherwise."
  value       = one(authentik_policy_expression.existing_account_request[*].id)
}

output "approver_role_id" {
  description = "Request mode: the approver's RBAC role. An app stack grants it more object permissions with it, as stacks/tv/members.tf does for TV Trial. Null in open mode."
  value       = one(authentik_rbac_role.approver[*].id)
}
