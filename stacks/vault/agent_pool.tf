# Agent pool (specs/003-agent-pool, sub.backup): the hourly backup Loop task
# in the Pool's pod (stacks/agent-pool, service account agent-pool-backup) copies the Pool's stored sign-ins to secret/agent-pool-auths,
# and the Pool's init container restores them from there onto an empty volume
# (through ESO, which reads with its own role). The job may write that one path
# and nothing else; secret/agent-pool (Client keys, management key) is not in it.
resource "vault_policy" "agent_pool_backup" {
  name   = "agent-pool-backup"
  policy = <<-EOT
    path "secret/data/agent-pool-auths" {
      capabilities = ["create", "update", "read"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "agent_pool_backup" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "agent-pool-backup"
  bound_service_account_names      = ["agent-pool-backup"]
  bound_service_account_namespaces = ["agent-pool"]
  token_policies                   = [vault_policy.agent_pool_backup.name]
  # One login per run; a run takes seconds.
  token_ttl     = 600
  token_max_ttl = 600
}
