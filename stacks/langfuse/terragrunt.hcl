include "root" {
  path = find_in_parent_folders()
}

# Tier-1 stack (PG state backend). The root terragrunt.hcl generates backend.tf,
# providers.tf, cloudflare_provider.tf and tiers.tf; do not hand-write them.

dependency "platform" {
  config_path  = "../platform"
  skip_outputs = true
}

dependency "vault" {
  config_path  = "../vault"
  skip_outputs = true
}

dependency "external-secrets" {
  config_path  = "../external-secrets"
  skip_outputs = true
}

# The stores Langfuse uses must exist before it starts and migrates:
# the langfuse database and its pg-langfuse static role (dbaas, vault), the
# langfuse ClickHouse user and its password at secret/generated/langfuse/clickhouse
# (claude-sessions), and the langfuse bucket with its key at
# secret/garage-apps/langfuse (garage).
dependency "dbaas" {
  config_path  = "../dbaas"
  skip_outputs = true
}

dependency "claude_sessions" {
  config_path  = "../claude-sessions"
  skip_outputs = true
}

dependency "garage" {
  config_path  = "../garage"
  skip_outputs = true
}
