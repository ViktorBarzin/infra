# Agent eval runs (viktor/agent-evals): the runner mints a 24 h token with this
# policy per eval and hands it to Claude Code and Pi as VAULT_TOKEN, so an
# unattended run can read secrets the way a daily session does but never write.
# Viktor, 2026-12-24.
resource "vault_policy" "agent_eval_readonly" {
  name   = "agent-eval-readonly"
  policy = <<-EOT
    path "secret/data/*"     { capabilities = ["read"] }
    path "secret/metadata/*" { capabilities = ["read", "list"] }
    path "sys/mounts"        { capabilities = ["read"] }
  EOT
}
